import Foundation
import AppKit
import ApplicationServices

class AppleNotesManager {
    static let shared = AppleNotesManager()

    private static let notesBundleIdentifier = "com.apple.Notes"
    private static let permissionErrorNumbers: Set<Int> = [-1743, -1744, -1750]

    private var cachedNotes: [NoteFile]? = nil
    private var isFetching = false
    private var pendingCompletions: [([NoteFile]) -> Void] = []
    private(set) var lastError: String? = nil

    func clearCache() {
        cachedNotes = nil
        lastError = nil
    }

    func preloadCache() {
        guard cachedNotes == nil, !isFetching else { return }
        fetchNotes { _ in }
    }

    private func ensureNotesRunning(completion: @escaping () -> Void) {
        if !NSRunningApplication.runningApplications(withBundleIdentifier: Self.notesBundleIdentifier).isEmpty {
            completion()
            return
        }

        let notesURL = NSWorkspace.shared.urlForApplication(withBundleIdentifier: Self.notesBundleIdentifier)
            ?? URL(fileURLWithPath: "/System/Applications/Notes.app")
        let config = NSWorkspace.OpenConfiguration()
        config.activates = false
        NSWorkspace.shared.openApplication(at: notesURL, configuration: config) { _, _ in
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                completion()
            }
        }
    }

    /// Checks and, if undetermined, prompts the user for Automation permission to control Apple Notes.
    /// Must be called off the main thread when `askUserIfNeeded` is true to avoid deadlocking TCC.
    private func requestAutomationPermission() -> OSStatus {
        let target = NSAppleEventDescriptor(bundleIdentifier: Self.notesBundleIdentifier)
        return AEDeterminePermissionToAutomateTarget(
            target.aeDesc,
            typeWildCard,
            typeWildCard,
            true
        )
    }

    private func notifyPermissionDenied(detail: String) {
        let appName = Bundle.main.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String
            ?? Bundle.main.object(forInfoDictionaryKey: "CFBundleName") as? String
            ?? "NotesBar"
        let message = "\(appName) doesn't have permission to control Apple Notes.\n\nGrant permission in System Settings > Privacy & Security > Automation.\n\n\(detail)"
        DispatchQueue.main.async {
            self.lastError = message
            NotificationCenter.default.post(
                name: .appleNotesPermissionDenied,
                object: detail
            )
        }
    }

    func fetchNotes(completion: @escaping ([NoteFile]) -> Void) {
        // Immediately return cached notes if available for instant UI
        if let cached = cachedNotes, !cached.isEmpty {
            DispatchQueue.main.async {
                completion(cached)
            }
        }

        pendingCompletions.append(completion)

        // Prevent concurrent fetches
        guard !isFetching else { return }
        isFetching = true

        ensureNotesRunning {
            self.performFetch { notes in
                self.finishFetching(with: notes)
            }
        }
    }

    private func finishFetching(with notes: [NoteFile]) {
        if !notes.isEmpty || lastError == nil {
            self.cachedNotes = notes
        }
        self.isFetching = false
        let completions = self.pendingCompletions
        self.pendingCompletions.removeAll()
        for completion in completions {
            completion(notes)
        }
    }

    private func runAppleScriptWithRetry(_ scriptSource: String, maxRetries: Int = 3, completion: @escaping (String?) -> Void) {
        DispatchQueue.global(qos: .userInitiated).async {
            let permissionStatus = self.requestAutomationPermission()
            if permissionStatus == OSStatus(errAEEventNotPermitted) {
                self.notifyPermissionDenied(detail: "Automation permission for Apple Notes was denied (-1743).")
                DispatchQueue.main.async {
                    completion(nil)
                }
                return
            }

            var attempt = 0
            var finalOutput: String? = nil
            var lastErrorNumber: Int = 0

            while attempt < maxRetries {
                attempt += 1
                guard let script = NSAppleScript(source: scriptSource) else {
                    print("Failed to compile AppleScript")
                    break
                }

                var errorInfo: NSDictionary?
                let descriptor = script.executeAndReturnError(&errorInfo)

                if let errorInfo = errorInfo {
                    let errorNumber = errorInfo[NSAppleScript.errorNumber] as? Int ?? 0
                    let errorMessage = errorInfo[NSAppleScript.errorMessage] as? String ?? ""
                    lastErrorNumber = errorNumber
                    print("AppleScript attempt \(attempt) failed: \(errorMessage) (\(errorNumber))")

                    // Permission / not-authorized errors — retrying will never help
                    if Self.permissionErrorNumbers.contains(errorNumber) {
                        self.notifyPermissionDenied(detail: errorMessage)
                        break
                    }

                    if attempt < maxRetries {
                        if errorNumber == -600 || errorNumber == -10004 {
                            DispatchQueue.main.async {
                                self.ensureNotesRunning {}
                            }
                        }
                        Thread.sleep(forTimeInterval: 1.5)
                    }
                } else {
                    finalOutput = descriptor.stringValue
                    DispatchQueue.main.async {
                        self.lastError = nil
                    }
                    break
                }
            }

            // If all retries exhausted, notify about the failure
            // Skip if we already posted a permission-denied notification
            if finalOutput == nil && attempt == maxRetries
                && !Self.permissionErrorNumbers.contains(lastErrorNumber) {
                let appName = Bundle.main.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String
                    ?? Bundle.main.object(forInfoDictionaryKey: "CFBundleName") as? String
                    ?? "NotesBar"
                let message = "Make sure \(appName) has permission to control Notes in System Settings > Privacy & Security > Automation."
                DispatchQueue.main.async {
                    self.lastError = message
                    NotificationCenter.default.post(
                        name: .appleNotesFetchFailed,
                        object: message
                    )
                }
            }

            DispatchQueue.main.async {
                completion(finalOutput)
            }
        }
    }

    private func performFetch(completion: @escaping ([NoteFile]) -> Void) {
        let scriptSource = """
        tell application "Notes"
            set epoch to current date
            set year of epoch to 1970
            set month of epoch to 1
            set day of epoch to 1
            set time of epoch to 0
            set out to ""
            repeat with acc in accounts
                repeat with aFolder in folders of acc
                    set fName to name of aFolder
                    if fName is not "Recently Deleted" then
                        repeat with aNote in notes of aFolder
                            set uTime to (modification date of aNote) - epoch
                            set out to out & (id of aNote) & "|||" & (name of aNote) & "|||" & fName & "|||" & uTime & "\\n"
                        end repeat
                    end if
                end repeat
            end repeat
            return out
        end tell
        """
        
        runAppleScriptWithRetry(scriptSource) { output in
            guard let output = output else {
                completion([])
                return
            }
            
            var folderDict: [String: [NoteFile]] = [:]
            var seenIds = Set<String>()
            
            let lines = output.components(separatedBy: .newlines)
            for line in lines where !line.isEmpty {
                let parts = line.components(separatedBy: "|||")
                if parts.count >= 4 {
                    let id = parts[0]
                    
                    if seenIds.contains(id) { continue }
                    seenIds.insert(id)
                    
                    let name = parts[1]
                    let folderName = parts[2]
                    let timeInterval = TimeInterval(parts[3]) ?? 0
                    let modificationDate = Date(timeIntervalSince1970: timeInterval)
                    
                    let noteFile = NoteFile(
                        id: id,
                        name: name,
                        path: id, // Using ID as path for Apple Notes
                        relativePath: "\(folderName)/\(name)",
                        isDirectory: false,
                        source: .appleNotes,
                        modificationDate: modificationDate
                    )
                    
                    folderDict[folderName, default: []].append(noteFile)
                }
            }
            
            var resultNotes: [NoteFile] = []
            for (folderName, childNotes) in folderDict {
                // Initial sorting will be handled by the UI based on SortOption, 
                // but we can default sort here just in case.
                let sortedChildren = childNotes.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
                
                let folderNode = NoteFile(
                    id: "folder-\(folderName)",
                    name: folderName,
                    path: "folder-\(folderName)", // Dummy path for folder
                    relativePath: folderName,
                    isDirectory: true,
                    children: sortedChildren,
                    source: .appleNotes,
                    modificationDate: nil // Folders themselves don't strictly need a mod date for sorting if we only sort files
                )
                resultNotes.append(folderNode)
            }
            
            let sortedResult = resultNotes.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
            completion(sortedResult)
        }
    }
    
    func fetchNoteBody(id: String, completion: @escaping (String) -> Void) {
        let scriptSource = "tell application \"Notes\" to get body of note id \"\(id)\""
        runAppleScriptWithRetry(scriptSource) { output in
            completion(output ?? "Error loading note.")
        }
    }
    
    func openNoteInNotesApp(id: String) {
        let scriptSource = """
        tell application "Notes"
            activate
            show note id "\(id)"
        end tell
        """
        executeInteractiveAppleScript(scriptSource, actionName: "openNoteInNotesApp")
    }

    func createNewNote() {
        let scriptSource = """
        tell application "Notes"
            activate
            set newNote to make new note
            show newNote
        end tell
        """
        executeInteractiveAppleScript(scriptSource, actionName: "createNewNote")
    }

    private func executeInteractiveAppleScript(_ scriptSource: String, actionName: String) {
        ensureNotesRunning {
            DispatchQueue.global(qos: .userInitiated).async {
                let permissionStatus = self.requestAutomationPermission()
                if permissionStatus == OSStatus(errAEEventNotPermitted) {
                    self.notifyPermissionDenied(detail: "Automation permission for Apple Notes was denied (-1743).")
                    return
                }

                guard let script = NSAppleScript(source: scriptSource) else { return }
                var errorInfo: NSDictionary?
                script.executeAndReturnError(&errorInfo)
                if let errorInfo = errorInfo {
                    let errorNumber = errorInfo[NSAppleScript.errorNumber] as? Int ?? 0
                    let errorMessage = errorInfo[NSAppleScript.errorMessage] as? String ?? ""
                    print("\(actionName) AppleScript failed: \(errorMessage) (\(errorNumber))")
                    if Self.permissionErrorNumbers.contains(errorNumber) {
                        self.notifyPermissionDenied(detail: errorMessage)
                    }
                }
            }
        }
    }
}

extension Notification.Name {
    static let appleNotesPermissionDenied = Notification.Name("appleNotesPermissionDenied")
    static let appleNotesFetchFailed = Notification.Name("appleNotesFetchFailed")
}
