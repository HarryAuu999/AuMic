//
//  AuMicApp.swift
//  AuMic Watch App
//
//  Created by 金相羽 on 12/11/2026.
//

import SwiftUI
import AppIntents

@main
struct AuMic_Watch_AppApp: App {
    var body: some Scene {
        WindowGroup {
            ContentView()
        }
    }
}

struct OpenAuMic: AppIntent {
    static let title: LocalizedStringResource = "打开 AuMic"
    static let supportedModes: IntentModes = .foreground(.immediate)

    func perform() async throws -> some IntentResult { .result() }
}

struct AuMicShortcuts: AppShortcutsProvider {
    static var appShortcuts: [AppShortcut] {
        AppShortcut(intent: OpenAuMic(), phrases: ["打开 \(.applicationName)"],
                    shortTitle: "打开 AuMic", systemImageName: "waveform")
    }
}
