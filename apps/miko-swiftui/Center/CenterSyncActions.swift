// SPDX-License-Identifier: GPL-3.0-only
import AppKit
import SwiftUI
import Foundation

extension CenterModel {
    func openSyncPanel(preselect devices: [String] = [], app: AndroidApp? = nil) {
        syncPanel.present(model: self, preselect: devices, app: app)
    }

    func reportSyncError(_ message: String) {
        if syncPanel.isVisible { syncPanel.showError(message) }
        else { showError(message) }
    }

    func refreshSyncStatus(checkDisconnect: Bool = false) {
        call("sync.status", [:]) { [weak self] result in
            if case .success(let value) = result, let self {
                let old = self.syncHub.session
                CenterSyncSession.apply(value, to: self.syncHub)
                if checkDisconnect, !self.isAppHost, let old, old != self.syncHub.session {
                    let current = self.syncHub.session
                    let lost = Set(old.followers.map(\.device)).subtracting(current?.followers.map(\.device) ?? [])
                    if current == nil {
                        self.reportSyncError(self.text("同步已结束，请检查主控和跟随端。", "Sync ended. Check the leader and followers."))
                    } else if !lost.isEmpty && current?.leader == old.leader {
                        self.reportSyncError(self.text("跟随端已断开", "Follower disconnected") + " · " + lost.sorted().joined(separator: ", "))
                    }
                }
            }
        }
    }

    func startSync(leader: String, followers: [String], options: SyncOptionsModel) {
        let params: [String: Any] = [
            "leader": leader,
            "followers": followers,
            "options": [
                "adaptation": options.adaptation.rawValue,
                "sync_keyboard": options.sync_keyboard,
                "sync_text": options.sync_text,
                "sync_tool_keys": options.sync_tool_keys,
                "lock_followers": options.lock_followers,
                "jitter_ms": options.jitter_ms,
            ],
        ]
        call("sync.start", params) { [weak self] result in
            guard let self else { return }
            switch result {
            case .success(let value):
                CenterSyncSession.apply(value, to: self.syncHub)
                self.reportCurrentSyncLeaderDisplay()
                // Ensure the leader has an open player window so input flows immediately.
                if self.players[leader] == nil && !self.avoAppWindows.hasWindow(device: leader) {
                    self.openGame(leader)
                }
            case .failure(let error):
                self.reportSyncError(self.readable(error))
            }
        }
    }

    func stopSync() {
        call("sync.stop", [:]) { [weak self] result in
            guard let self else { return }
            switch result {
            case .success:
                self.syncHub.applySession(nil)
            case .failure(let error):
                self.reportSyncError(self.readable(error))
            }
        }
    }

    func setSyncLeader(_ device: String) {
        if let currentLeader = syncHub.session?.leader,
           currentLeader != device,
           avoAppWindows.hasActiveScript(device: currentLeader) ||
           players[currentLeader].map({ $0.transport.scriptRecording != .idle || $0.transport.scriptPlayback != .idle }) == true {
            reportSyncError(text("主控端正在录制或回放脚本，请先停止后再切换主控。", "Stop recording or playback on the leader before switching control."))
            return
        }
        call("sync.set_leader", ["device": device]) { [weak self] result in
            guard let self else { return }
            switch result {
            case .success(let value):
                CenterSyncSession.apply(value, to: self.syncHub)
                self.reportCurrentSyncLeaderDisplay()
            case .failure(let error):
                self.reportSyncError(self.readable(error))
            }
        }
    }

    func setSyncOptions(_ options: SyncOptionsModel) {
        let params: [String: Any] = [
            "options": [
                "adaptation": options.adaptation.rawValue,
                "sync_keyboard": options.sync_keyboard,
                "sync_text": options.sync_text,
                "sync_tool_keys": options.sync_tool_keys,
                "lock_followers": options.lock_followers,
                "jitter_ms": options.jitter_ms,
            ],
        ]
        call("sync.set_options", params) { [weak self] result in
            guard let self else { return }
            switch result {
            case .success(let value):
                CenterSyncSession.apply(value, to: self.syncHub)
            case .failure(let error):
                self.reportSyncError(self.readable(error))
            }
        }
    }

    func addSyncFollower(_ device: String, completion: ((Bool) -> Void)? = nil) {
        call("sync.add_follower", ["device": device]) { [weak self] result in
            guard let self else { completion?(false); return }
            switch result {
            case .success(let value):
                CenterSyncSession.apply(value, to: self.syncHub)
                completion?(true)
            case .failure(let error):
                self.reportSyncError(self.readable(error))
                completion?(false)
            }
        }
    }

    func removeSyncFollower(_ device: String) {
        call("sync.remove_follower", ["device": device]) { [weak self] result in
            guard let self else { return }
            switch result {
            case .success(let value): CenterSyncSession.apply(value, to: self.syncHub)
            case .failure(let error): self.reportSyncError(self.readable(error))
            }
        }
    }

}
