import Foundation

@MainActor
extension AppViewModel {
    /// 删掉的是当前连接的机器时要真正切回本地；只清选中状态的话，请求仍会发往已删除的机器，
    /// 轮询结果还会被当成本地设置保存。
    func removeRemoteMachine(id: UUID) async {
        let wasActive = self.remoteMachineStore.activeTargetID == id
        self.remoteMachineStore.removeMachine(id: id)
        if wasActive {
            await self.switchToMachineTarget(.local)
        }
    }

    /// 当前连接的机器改了地址或密钥时按新配置重连；新配置连不上就退回本地，不能继续用旧地址。
    func updateRemoteMachine(_ machine: RemoteMachine) async {
        let previous = self.remoteMachineStore.machines.first { $0.id == machine.id }
        self.remoteMachineStore.updateMachine(machine)

        guard self.remoteMachineStore.activeTargetID == machine.id,
              let previous,
              previous.controllerAddress != machine.controllerAddress || previous.secret != machine.secret
        else { return }

        if await !self.switchToMachineTarget(.remote(machine)) {
            await self.switchToMachineTarget(.local)
        }
    }

    /// 返回是否真的完成了切换；远程机器连不上时保持原状并返回 false。
    @discardableResult
    func switchToMachineTarget(_ target: MachineTarget) async -> Bool {
        if case let .remote(machine) = target {
            let status = await self.remoteMachineStore.refreshConnectivity(for: machine)
            guard status.isConnected else { return false }
        }

        self.remoteMachineStore.selectTarget(target)

        self.cancelPolling()
        self.resetTrafficPresentation()
        self.clearLogPresentation()
        self.clearProxyPresentation()
        self.ruleItems = []
        self.connectionsStore.connections = []
        self.connectionsStore.connectionsCount = 0

        switch target {
        case .local:
            self.appendLog(level: "info", message: self.tr("log.remote.switched_to_local"))
            if let configPath = await self.resolveSelectedConfigPath() {
                self.applyExternalControllerFromSelectedConfigFile(configPath: configPath)
            } else {
                let fallback = "127.0.0.1:9090"
                self.controller = fallback
                self.controllerSecret = nil
                self.externalControllerDisplay = fallback
                self.localExternalControllerDisplay = fallback
                self.applyExternalUIConfiguration(hasURL: false, name: nil)
                self.ensureAPIClient()
            }

            if let snapshot = self.loadPersistedEditableSettingsSnapshot() {
                self.applyEditableSettingsSnapshotToUI(snapshot)
                self.preserveLocalSettingsOnNextSync = true
                self.pendingAppLaunchOverlaySettings = snapshot
            }
            self.lastSyncedEditableSettings = nil

        case let .remote(machine):
            self.appendLog(
                level: "info",
                message: self.tr("log.remote.switched_to_remote", machine.name, machine.displayAddress))
            self.controller = machine.controllerAddress
            self.controllerSecret = machine.secret
            self.externalControllerDisplay = machine.displayAddress
            self.applyExternalUIConfiguration(hasURL: false, name: nil)
            self.ensureAPIClient()
            self.lastSyncedEditableSettings = nil
            self.preserveLocalSettingsOnNextSync = false
        }

        await self.refreshFromAPI(includeSlowCalls: true)

        if self.lastSyncedEditableSettings == nil {
            _ = try? await self.fetchRuntimeConfigSnapshot()
        }

        if case .local = target {
            await self.applyPendingAppLaunchSettingsOverlayIfNeeded(syncSystemProxyPort: false)
            self.refreshSSIDStrategyState(requestAuthorizationIfNeeded: self.ssidStrategyEnabled)
            await self.applySSIDStrategyForCurrentSSIDIfNeeded()
        }

        switch target {
        case .remote:
            self.statusText = (self.apiStatus == .healthy || self.apiStatus == .degraded)
                ? "Running" : "Stopped"
        case .local:
            if !self.processManager.isRunning {
                self.statusText = "Stopped"
            }
        }

        if self.apiStatus == .healthy || self.apiStatus == .degraded {
            self.startPolling()
        }
        return true
    }
}
