// SPDX-License-Identifier: GPL-3.0-only
import Foundation

extension CenterModel {
    func routeAvoSync(_ method: String, _ params: [String: Any], done: @escaping CenterRequestTracker.Completion) {
        if ["sync.display", "sync.set_display", "sync.report"].contains(method) {
            done(.success(NSNull()))
            return
        }
        if method == "sync.stop" {
            sendCenterRequest("avo.sync", [:], onProgress: nil, readTimeout: nil) { done($0.map { _ in NSNull() }) }
            return
        }
        sendCenterRequest("avo.list", [:], onProgress: nil, readTimeout: nil) { [weak self] result in
            guard let self else { return }
            do {
                let list = try self.decode(result.get(), as: [AvoPlayerConnection].self)
                let boots = Dictionary(uniqueKeysWithValues: list.map { ($0.device, $0.boot_id) })
                let names = Dictionary(uniqueKeysWithValues: list.map { ($0.boot_id, $0.device) })
                if method == "sync.status" {
                    self.sendCenterRequest("avo.sync_status", [:], onProgress: nil, readTimeout: nil) { [weak self] status in
                        guard let self else { return }
                        done(status.map { value in
                            guard let state = value as? [String: Any], let boot = state["leader"] as? String,
                                  let leader = names[boot] else { return NSNull() }
                            let followers = (state["followers"] as? [String] ?? []).compactMap { names[$0] }
                            return self.presentAvoSync(leader, followers, id: boot, state: state)
                        })
                    }
                    return
                }
                let previous = self.syncHub.session
                var leader = previous?.leader
                var followers = previous?.followers.map(\.device) ?? []
                switch method {
                case "sync.start":
                    leader = params["leader"] as? String
                    followers = params["followers"] as? [String] ?? []
                case "sync.set_leader":
                    if let next = params["device"] as? String, let current = leader, next != current {
                        followers.removeAll { $0 == next }
                        followers.append(current)
                        leader = next
                    }
                case "sync.add_follower":
                    if let add = params["device"] as? String, !followers.contains(add) { followers.append(add) }
                case "sync.remove_follower":
                    followers.removeAll { $0 == params["device"] as? String }
                default:
                    break
                }
                guard let leader, let boot = boots[leader] else {
                    throw CenterMessageError(message: text("主控设备需要处于运行状态。", "The leader device must be running."))
                }
                let targetBoots = followers.compactMap { boots[$0] }
                guard followers.count == targetBoots.count else {
                    throw CenterMessageError(message: text("跟随设备需要处于运行状态。", "Follower devices must be running."))
                }
                var request: [String: Any] = followers.isEmpty ? [:] : ["leader": boot, "followers": targetBoots]
                if !followers.isEmpty {
                    if let options = params["options"] as? [String: Any] {
                        request["options"] = options.filter { ["adaptation", "sync_keyboard", "sync_text", "sync_tool_keys", "lock_followers", "jitter_ms"].contains($0.key) }
                    } else if let options = previous?.options {
                        request["options"] = ["adaptation": options.adaptation.rawValue, "sync_keyboard": options.sync_keyboard,
                                              "sync_text": options.sync_text, "sync_tool_keys": options.sync_tool_keys,
                                              "lock_followers": options.lock_followers, "jitter_ms": options.jitter_ms]
                    }
                }
                self.sendCenterRequest("avo.sync", request, onProgress: nil, readTimeout: nil) { [weak self] response in
                    guard let self else { return }
                    done(response.map { value in
                        guard let state = value as? [String: Any] else { return NSNull() }
                        return self.presentAvoSync(leader, followers, id: boot, state: state)
                    })
                }
            } catch { done(.failure(error)) }
        }
    }

    private func presentAvoSync(_ leader: String, _ followers: [String], id: String, state: [String: Any]) -> Any {
        let current = syncHub.session
        let config = state["options"] as? [String: Any]
        var options = SyncOptionsModel()
        if let adaptation = config?["adaptation"] as? String, let mode = SyncAdaptation(rawValue: adaptation) { options.adaptation = mode }
        options.sync_keyboard = config?["sync_keyboard"] as? Bool ?? options.sync_keyboard
        options.sync_text = config?["sync_text"] as? Bool ?? options.sync_text
        options.sync_tool_keys = config?["sync_tool_keys"] as? Bool ?? options.sync_tool_keys
        options.lock_followers = config?["lock_followers"] as? Bool ?? options.lock_followers
        options.jitter_ms = config?["jitter_ms"] as? Int ?? options.jitter_ms
        let session = SyncSessionModel(
            id: id, leader: leader, leader_display: current?.leader == leader ? current?.leader_display : nil,
            followers: followers.map { SyncFollowerModel(device: $0, display: nil, status: .ready, counters: .init()) },
            options: options, started_at: current?.started_at ?? ISO8601DateFormatter().string(from: Date()))
        return (try? JSONSerialization.jsonObject(with: JSONEncoder().encode(session))) ?? NSNull()
    }
}
