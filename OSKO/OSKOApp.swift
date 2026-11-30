//
//  OSKOApp.swift
//  OSKO
//
//  Created by Oscar Info Giraldo on 6/11/26.
//

import AppKit
import SwiftUI

final class OSKOAppDelegate: NSObject, NSApplicationDelegate {
    private(set) var viewModel: OSKOViewModel?
    private(set) var panelController: OSKOPanelController?

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)

        // Hosted unit tests launch this app; never let them touch the user's real memory store.
        let isHostedTestRun = ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil
        let vm = isHostedTestRun
            ? OSKOViewModel(memoryManager: SQLiteMemoryStore(
                directory: FileManager.default.temporaryDirectory
                    .appendingPathComponent("OSKOHostedTests-\(UUID().uuidString)", isDirectory: true)))
            : OSKOViewModel()
        let controller = OSKOPanelController(viewModel: vm)
        self.viewModel = vm
        self.panelController = controller
        controller.showPanel()
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        panelController?.showPanel()
        return false
    }

    func applicationWillTerminate(_ notification: Notification) {
        viewModel?.speechRecognizer.stopListening()
        viewModel?.voiceSynthesizer.stopSpeaking()
        panelController?.panel.close()
    }
}

@main
struct OSKOApp: App {
    @NSApplicationDelegateAdaptor(OSKOAppDelegate.self) private var appDelegate

    var body: some Scene {
        Settings {
            EmptyView()
        }
    }
}
