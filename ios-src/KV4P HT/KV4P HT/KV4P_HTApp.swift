//
//  KV4P_HTApp.swift
//  KV4P HT
//
//  Created by Joshua Williams on 5/28/26.
//

import SwiftUI

@main
struct KV4P_HTApp: App {
    #if DEBUG
    // Set only in the process that hosts the unit test bundle. UI tests launch
    // the app as a separate process without it, so they still get the real UI.
    private static let isHostingUnitTests =
        ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil
    #endif

    var body: some Scene {
        WindowGroup {
            #if DEBUG
            // Keep RadioStore (BLE, AVAudioEngine) out of unit test runs: a stuck
            // audio service on the Mac aborts the host before any test starts.
            if Self.isHostingUnitTests {
                Color.clear
            } else {
                ContentView()
            }
            #else
            ContentView()
            #endif
        }
    }
}
