import AVFoundation
import CoreAudio
import Foundation
import IOKit.audio
import os

struct PrioritizedDevice: Codable, Identifiable {
    let id: String
    let name: String
    let priority: Int
    var modelUID: String?
}

enum AudioInputMode: String, CaseIterable {
    case systemDefault = "System Default"
    case custom = "Custom Device"
    case prioritized = "Prioritized"
}

class AudioDeviceManager: ObservableObject {
    let logger = Logger(subsystem: "com.prakashjoshipax.voiceink", category: "AudioDeviceManager")
    @Published var availableDevices: [(id: AudioDeviceID, uid: String, name: String)] = []
    @Published var selectedDeviceID: AudioDeviceID?
    @Published var inputMode: AudioInputMode = .custom
    @Published var prioritizedDevices: [PrioritizedDevice] = []
    @Published private(set) var inputChannelsByDevice: [AudioDeviceID: [AudioInputChannel]] = [:]
    @Published private(set) var inputChannelsByDeviceUID: [String: [UInt32]] = UserDefaults.standard.audioInputChannelsByDeviceUID

    private struct CachedDeviceAttributes {
        var uid: String?
        var name: String?
        var modelUID: String?
        var hasModelUID = false
        var isInternalMicrophone: Bool?
    }

    @Published var recordingDeviceSession = RecordingDeviceSession()
    var clamshellStateMonitor: ClamshellStateMonitor?
    private var deviceListListener: AudioObjectPropertyListenerBlock?
    private var defaultInputDeviceListener: AudioObjectPropertyListenerBlock?
    private var dataSourceListeners: [AudioDeviceID: AudioObjectPropertyListenerBlock] = [:]
    private let deviceDiscoveryQueue = DispatchQueue(
        label: "com.prakashjoshipax.voiceink.audioDeviceDiscovery", qos: .userInitiated)
    private let cacheLock = NSLock()
    private var deviceAttributesCache: [AudioDeviceID: CachedDeviceAttributes] = [:]
    private var idleNotificationDebounceWorkItem: DispatchWorkItem?
    private var pendingDeviceListChange = false
    private var pendingDefaultInputChange = false
    private let idleNotificationDebounceInterval: TimeInterval = 0.2

    var isRecordingActive: Bool { recordingDeviceSession.isActive }
    var activeRecordingDeviceID: AudioDeviceID? { recordingDeviceSession.activeDeviceID }
    var isClamshellClosed: Bool { clamshellStateMonitor?.isClosed == true }

    static let shared = AudioDeviceManager()

    init() {
        loadPrioritizedDevices()

        if let savedMode = UserDefaults.standard.audioInputModeRawValue,
            let mode = AudioInputMode(rawValue: savedMode)
        {
            inputMode = mode
        } else {
            inputMode = .systemDefault
        }

        setupRecordingDeviceRouting()

        loadAvailableDevices { [weak self] in
            self?.initializeSelectedDevice()
        }

        setupDeviceChangeNotifications()
        setupDefaultInputDeviceNotifications()
    }

    func getSystemDefaultDevice() -> AudioDeviceID? {
        var deviceID = AudioDeviceID(0)
        var propertySize = UInt32(MemoryLayout<AudioDeviceID>.size)
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultInputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )

        let status = AudioObjectGetPropertyData(
            AudioObjectID(kAudioObjectSystemObject),
            &address,
            0,
            nil,
            &propertySize,
            &deviceID
        )

        guard status == noErr, deviceID != 0 else {
            logger.error("Failed to get system default device: \(status, privacy: .public)")
            return nil
        }
        return deviceID
    }

    func getSystemDefaultDeviceName() -> String? {
        guard let deviceID = getSystemDefaultDevice() else { return nil }
        return getDeviceName(deviceID: deviceID)
    }

    private func initializeSelectedDevice() {
        switch inputMode {
        case .systemDefault:
            break
        case .prioritized:
            selectHighestPriorityAvailableDevice()
        case .custom:
            if let savedUID = UserDefaults.standard.selectedAudioDeviceUID {
                let savedModelUID = UserDefaults.standard.selectedAudioDeviceModelUID
                if let found = findAvailableDevice(uid: savedUID, modelUID: savedModelUID) {
                    selectedDeviceID = found.id
                    if found.uid != savedUID || savedModelUID == nil {
                        updateCustomDeviceHints(deviceID: found.id, uid: found.uid)
                    }
                } else {
                    fallbackToDefaultDevice()
                }
            } else {
                fallbackToDefaultDevice()
            }
        }
    }

    private func isDeviceAvailable(_ deviceID: AudioDeviceID) -> Bool {
        return availableDevices.contains { $0.id == deviceID }
    }

    private func fallbackToDefaultDevice() {
        guard let newDeviceID = findBestAvailableDevice() else {
            logger.error("No input devices available!")
            selectedDeviceID = nil
            notifyDeviceChange()
            return
        }
        activateDevice(id: newDeviceID)
    }

    private func activateDevice(id: AudioDeviceID) {
        selectedDeviceID = id
        notifyDeviceChange()
    }

    func loadAvailableDevices(completion: (() -> Void)? = nil) {
        // Keep all Core Audio HAL enumeration off the main thread to avoid UI stalls during device churn.
        deviceDiscoveryQueue.async { [weak self] in
            guard let self else { return }

            var propertySize: UInt32 = 0
            var address = self.createPropertyAddress(selector: kAudioHardwarePropertyDevices)

            var result = AudioObjectGetPropertyDataSize(
                AudioObjectID(kAudioObjectSystemObject),
                &address,
                0,
                nil,
                &propertySize
            )
            if result != noErr {
                self.logger.error("Error getting audio device list size: \(result, privacy: .public)")
                return
            }

            let deviceCount = Int(propertySize) / MemoryLayout<AudioDeviceID>.size
            var deviceIDs = [AudioDeviceID](repeating: 0, count: deviceCount)

            if deviceCount > 0 {
                result = AudioObjectGetPropertyData(
                    AudioObjectID(kAudioObjectSystemObject),
                    &address,
                    0,
                    nil,
                    &propertySize,
                    &deviceIDs
                )
                if result != noErr {
                    self.logger.error("Error getting audio devices: \(result, privacy: .public)")
                    return
                }
            }

            var devices: [(id: AudioDeviceID, uid: String, name: String)] = []
            var inputChannels: [AudioDeviceID: [AudioInputChannel]] = [:]
            var discoveredAttributes: [AudioDeviceID: CachedDeviceAttributes] = [:]
            var dataSourceCapableDeviceIDs: [AudioDeviceID] = []

            for deviceID in deviceIDs {
                guard let name = self.queryDeviceName(deviceID: deviceID),
                    let uid = self.queryDeviceUID(deviceID: deviceID),
                    self.isValidInputDevice(deviceID: deviceID)
                else {
                    continue
                }

                let modelUID = self.queryDeviceModelUID(deviceID: deviceID)
                let isInternal = self.queryIsInternalMicrophone(deviceID: deviceID, knownUID: uid)
                devices.append((id: deviceID, uid: uid, name: name))
                inputChannels[deviceID] = AudioDeviceConfiguration.inputChannels(deviceID: deviceID)
                discoveredAttributes[deviceID] = CachedDeviceAttributes(
                    uid: uid,
                    name: name,
                    modelUID: modelUID,
                    hasModelUID: true,
                    isInternalMicrophone: isInternal
                )
                if self.hasInputDataSourceProperty(deviceID: deviceID) {
                    dataSourceCapableDeviceIDs.append(deviceID)
                }
            }

            self.replaceDeviceAttributesCache(with: discoveredAttributes)

            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.availableDevices = devices
                self.inputChannelsByDevice = inputChannels
                self.syncDataSourceListeners(for: dataSourceCapableDeviceIDs)
                if let currentID = self.selectedDeviceID, !devices.contains(where: { $0.id == currentID }) {
                    if !self.isRecordingActive {
                        if self.inputMode == .prioritized {
                            self.selectHighestPriorityAvailableDevice()
                        } else {
                            self.fallbackToDefaultDevice()
                        }
                    }
                }
                completion?()
            }
        }
    }

    func getDeviceName(deviceID: AudioDeviceID) -> String? {
        guard deviceID != 0 else { return nil }
        if let cached = cachedAttributes(for: deviceID)?.name {
            return cached
        }
        let name = queryDeviceName(deviceID: deviceID)
        if let name {
            updateCachedAttributes(for: deviceID) { $0.name = name }
        }
        return name
    }

    func selectedInputChannels(for deviceID: AudioDeviceID) -> [UInt32]? {
        guard !isInternalMicrophone(deviceID),
              let uid = availableDevices.first(where: { $0.id == deviceID })?.uid else { return nil }
        return inputChannelsByDeviceUID[uid]
    }

    func setInputChannels(_ channels: [UInt32]?, for deviceID: AudioDeviceID) {
        // A capture already in progress must keep its format and channel map until it stops.
        guard !isRecordingActive,
              let uid = availableDevices.first(where: { $0.id == deviceID })?.uid else { return }
        if let channels {
            let channelCount = UInt32(inputChannelsByDevice[deviceID]?.count ?? 0)
            guard let valid = AudioInputChannelSelection.validatedChannels(channels, deviceChannelCount: channelCount) else {
                return
            }
            inputChannelsByDeviceUID[uid] = valid
        } else {
            inputChannelsByDeviceUID.removeValue(forKey: uid)
        }
        UserDefaults.standard.audioInputChannelsByDeviceUID = inputChannelsByDeviceUID
        notifyDeviceChange()
    }

    func isValidInputDevice(deviceID: AudioDeviceID) -> Bool {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyStreamConfiguration,
            mScope: kAudioDevicePropertyScopeInput,
            mElement: kAudioObjectPropertyElementMain
        )

        var propertySize: UInt32 = 0
        var result = AudioObjectGetPropertyDataSize(
            deviceID,
            &address,
            0,
            nil,
            &propertySize
        )

        if result != noErr {
            logger.error(
                "Error checking input capability for device \(deviceID, privacy: .public): \(result, privacy: .public)")
            return false
        }

        let bufferListStorage = UnsafeMutableRawPointer.allocate(
            byteCount: Int(propertySize),
            alignment: MemoryLayout<AudioBufferList>.alignment
        )
        defer { bufferListStorage.deallocate() }
        let bufferList = bufferListStorage.assumingMemoryBound(to: AudioBufferList.self)

        result = AudioObjectGetPropertyData(
            deviceID,
            &address,
            0,
            nil,
            &propertySize,
            bufferList
        )

        if result != noErr {
            logger.error(
                "Error getting stream configuration for device \(deviceID, privacy: .public): \(result, privacy: .public)"
            )
            return false
        }

        return UnsafeMutableAudioBufferListPointer(bufferList).contains {
            $0.mNumberChannels > 0
        }
    }

    func selectDevice(id: AudioDeviceID) {
        if let deviceToSelect = availableDevices.first(where: { $0.id == id }) {
            let uid = deviceToSelect.uid
            let modelUID = getDeviceModelUID(deviceID: id)
            DispatchQueue.main.async {
                self.selectedDeviceID = id
                self.updateCustomDeviceHints(deviceID: id, uid: uid, modelUID: modelUID)
                self.notifyDeviceChange()
            }
        } else {
            logger.error("Attempted to select unavailable device: \(id, privacy: .public)")
            fallbackToDefaultDevice()
        }
    }

    func selectDeviceAndSwitchToCustomMode(id: AudioDeviceID) {
        if let deviceToSelect = availableDevices.first(where: { $0.id == id }) {
            let uid = deviceToSelect.uid
            let modelUID = getDeviceModelUID(deviceID: id)
            DispatchQueue.main.async {
                self.inputMode = .custom
                self.selectedDeviceID = id
                UserDefaults.standard.audioInputModeRawValue = AudioInputMode.custom.rawValue
                self.updateCustomDeviceHints(deviceID: id, uid: uid, modelUID: modelUID)
                self.notifyDeviceChange()
            }
        } else {
            logger.error("Attempted to select unavailable device: \(id, privacy: .public)")
            fallbackToDefaultDevice()
        }
    }

    func selectInputMode(_ mode: AudioInputMode) {
        inputMode = mode
        UserDefaults.standard.audioInputModeRawValue = mode.rawValue

        switch mode {
        case .systemDefault:
            break
        case .custom:
            if selectedDeviceID == nil {
                if let firstDevice = availableDevices.first {
                    selectDevice(id: firstDevice.id)
                }
            }
        case .prioritized:
            if selectedDeviceID == nil {
                selectHighestPriorityAvailableDevice()
            }
        }

        notifyDeviceChange()
    }

    private func loadPrioritizedDevices() {
        if let data = UserDefaults.standard.prioritizedDevicesData,
            let devices = try? JSONDecoder().decode([PrioritizedDevice].self, from: data)
        {
            prioritizedDevices = devices
        }
    }

    func savePrioritizedDevices() {
        if let data = try? JSONEncoder().encode(prioritizedDevices) {
            UserDefaults.standard.prioritizedDevicesData = data
        }
    }

    func addPrioritizedDevice(uid: String, name: String) {
        guard !prioritizedDevices.contains(where: { $0.id == uid }) else { return }
        let modelUID = availableDevices.first(where: { $0.uid == uid })
            .flatMap { getDeviceModelUID(deviceID: $0.id) }
        let nextPriority = (prioritizedDevices.map { $0.priority }.max() ?? -1) + 1
        let device = PrioritizedDevice(id: uid, name: name, priority: nextPriority, modelUID: modelUID)
        prioritizedDevices.append(device)
        savePrioritizedDevices()
    }

    func removePrioritizedDevice(id: String) {
        let wasSelected = selectedDeviceID == availableDevices.first(where: { $0.uid == id })?.id
        prioritizedDevices.removeAll { $0.id == id }

        let updatedDevices = prioritizedDevices.enumerated().map { index, device in
            PrioritizedDevice(id: device.id, name: device.name, priority: index, modelUID: device.modelUID)
        }

        prioritizedDevices = updatedDevices
        savePrioritizedDevices()

        if wasSelected && inputMode == .prioritized {
            selectHighestPriorityAvailableDevice()
        }
    }

    func updatePriorities(devices: [PrioritizedDevice]) {
        prioritizedDevices = devices
        savePrioritizedDevices()

        if inputMode == .prioritized {
            selectHighestPriorityAvailableDevice()
        }

        notifyDeviceChange()
    }

    private func selectHighestPriorityAvailableDevice() {
        let sortedDevices = prioritizedDevices.sorted { $0.priority < $1.priority }

        for saved in sortedDevices {
            guard let found = findAvailableDevice(uid: saved.id, modelUID: saved.modelUID) else {
                continue
            }
            guard isDeviceUsableForRecording(found.id) else { continue }
            selectedDeviceID = found.id
            if found.uid != saved.id || saved.modelUID == nil {
                rebindPrioritizedDevice(
                    savedUID: saved.id, newUID: found.uid, newModelUID: getDeviceModelUID(deviceID: found.id))
            }
            notifyDeviceChange()
            return
        }

        fallbackToDefaultDevice()
    }

    private func setupDeviceChangeNotifications() {
        var address = createPropertyAddress(selector: kAudioHardwarePropertyDevices)
        let listener: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            self?.handleDeviceListNotification()
        }
        let status = AudioObjectAddPropertyListenerBlock(
            AudioObjectID(kAudioObjectSystemObject), &address, .main, listener
        )
        if status == noErr {
            deviceListListener = listener
        } else {
            logger.error("Failed to add device change listener: \(status, privacy: .public)")
        }
    }

    private func handleDeviceListNotification() {
        invalidateDeviceAttributesCache()

        // Never delay disconnect detection while a recording is in progress.
        if isRecordingActive {
            cancelPendingIdleNotifications()
            performDeviceListChange()
            return
        }

        pendingDeviceListChange = true
        scheduleIdleNotificationDebounce()
    }

    private func performDeviceListChange() {
        loadAvailableDevices { [weak self] in
            guard let self = self else { return }

            if self.isRecordingActive {
                guard let activeDeviceID = self.activeRecordingDeviceID,
                    !self.isOperationalInputDevice(activeDeviceID)
                else {
                    return
                }
                self.requestRecordingDeviceChange(reason: .deviceUnavailable)
                return
            }

            if self.inputMode == .systemDefault {
                self.notifyDeviceChange()
                return
            }

            if self.inputMode == .prioritized {
                self.selectHighestPriorityAvailableDevice()
            } else if self.inputMode == .custom {
                self.reconcileCustomDeviceAfterListChange()
            }
        }
    }

    private func setupDefaultInputDeviceNotifications() {
        var address = createPropertyAddress(selector: kAudioHardwarePropertyDefaultInputDevice)
        let listener: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            self?.handleDefaultInputDeviceNotification()
        }
        let status = AudioObjectAddPropertyListenerBlock(
            AudioObjectID(kAudioObjectSystemObject), &address, .main, listener
        )
        if status == noErr {
            defaultInputDeviceListener = listener
        } else {
            logger.error("Failed to observe default input changes: \(status, privacy: .public)")
        }
    }

    private func handleDefaultInputDeviceNotification() {
        guard inputMode == .systemDefault else { return }

        if isRecordingActive {
            cancelPendingIdleNotifications()
            performDefaultInputDeviceChange()
            return
        }

        pendingDefaultInputChange = true
        scheduleIdleNotificationDebounce()
    }

    private func performDefaultInputDeviceChange() {
        loadAvailableDevices { [weak self] in
            guard let self, self.inputMode == .systemDefault else { return }
            self.notifyDeviceChange()
        }
    }

    // Coalesce bursty Core Audio notifications (e.g. Bluetooth or dock transitions) while idle.
    private func scheduleIdleNotificationDebounce() {
        idleNotificationDebounceWorkItem?.cancel()
        let workItem = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.idleNotificationDebounceWorkItem = nil
            let shouldReloadList = self.pendingDeviceListChange
            let shouldReloadDefault = self.pendingDefaultInputChange
            self.pendingDeviceListChange = false
            self.pendingDefaultInputChange = false

            if shouldReloadList {
                self.performDeviceListChange()
            } else if shouldReloadDefault, self.inputMode == .systemDefault {
                self.performDefaultInputDeviceChange()
            }
        }
        idleNotificationDebounceWorkItem = workItem
        DispatchQueue.main.asyncAfter(deadline: .now() + idleNotificationDebounceInterval, execute: workItem)
    }

    private func cancelPendingIdleNotifications() {
        idleNotificationDebounceWorkItem?.cancel()
        idleNotificationDebounceWorkItem = nil
        pendingDeviceListChange = false
        pendingDefaultInputChange = false
    }

    // Jack plug/unplug flips the built-in data source without necessarily changing the device list.
    private func syncDataSourceListeners(for deviceIDs: [AudioDeviceID]) {
        let activeIDs = Set(deviceIDs)

        for (deviceID, listener) in dataSourceListeners where !activeIDs.contains(deviceID) {
            removeDataSourceListener(for: deviceID, listener: listener)
            dataSourceListeners.removeValue(forKey: deviceID)
        }

        for deviceID in deviceIDs where dataSourceListeners[deviceID] == nil {
            var address = createPropertyAddress(
                selector: kAudioDevicePropertyDataSource,
                scope: kAudioDevicePropertyScopeInput
            )
            let listener: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
                self?.handleDataSourceChange(for: deviceID)
            }
            let status = AudioObjectAddPropertyListenerBlock(deviceID, &address, .main, listener)
            if status == noErr {
                dataSourceListeners[deviceID] = listener
            }
        }
    }

    private func removeDataSourceListener(
        for deviceID: AudioDeviceID,
        listener: @escaping AudioObjectPropertyListenerBlock
    ) {
        var address = createPropertyAddress(
            selector: kAudioDevicePropertyDataSource,
            scope: kAudioDevicePropertyScopeInput
        )
        AudioObjectRemovePropertyListenerBlock(deviceID, &address, .main, listener)
    }

    private func handleDataSourceChange(for deviceID: AudioDeviceID) {
        invalidateDeviceAttributes(for: deviceID)

        deviceDiscoveryQueue.async { [weak self] in
            guard let self else { return }
            let isInternal = self.queryIsInternalMicrophone(deviceID: deviceID)
            self.updateCachedAttributes(for: deviceID) { $0.isInternalMicrophone = isInternal }

            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                if self.isRecordingActive,
                    self.isClamshellClosed,
                    self.activeRecordingDeviceID == deviceID,
                    isInternal
                {
                    self.requestRecordingDeviceChange(reason: .closedLid)
                    return
                }
                self.objectWillChange.send()
                self.notifyDeviceChange()
            }
        }
    }

    private func hasInputDataSourceProperty(deviceID: AudioDeviceID) -> Bool {
        var address = createPropertyAddress(
            selector: kAudioDevicePropertyDataSource,
            scope: kAudioDevicePropertyScopeInput
        )
        return AudioObjectHasProperty(deviceID, &address)
    }

    private func cachedAttributes(for deviceID: AudioDeviceID) -> CachedDeviceAttributes? {
        cacheLock.lock()
        defer { cacheLock.unlock() }
        return deviceAttributesCache[deviceID]
    }

    private func updateCachedAttributes(
        for deviceID: AudioDeviceID,
        mutate: (inout CachedDeviceAttributes) -> Void
    ) {
        cacheLock.lock()
        mutate(&deviceAttributesCache[deviceID, default: CachedDeviceAttributes()])
        cacheLock.unlock()
    }

    private func replaceDeviceAttributesCache(with attributes: [AudioDeviceID: CachedDeviceAttributes]) {
        cacheLock.lock()
        deviceAttributesCache = attributes
        cacheLock.unlock()
    }

    private func invalidateDeviceAttributesCache() {
        cacheLock.lock()
        deviceAttributesCache.removeAll()
        cacheLock.unlock()
    }

    private func invalidateDeviceAttributes(for deviceID: AudioDeviceID) {
        cacheLock.lock()
        deviceAttributesCache.removeValue(forKey: deviceID)
        cacheLock.unlock()
    }

    private func queryDeviceName(deviceID: AudioDeviceID) -> String? {
        let name = getCFStringDeviceProperty(
            deviceID: deviceID,
            selector: kAudioDevicePropertyDeviceNameCFString)
        return name as String?
    }

    private func queryDeviceUID(deviceID: AudioDeviceID) -> String? {
        let uid = getCFStringDeviceProperty(
            deviceID: deviceID,
            selector: kAudioDevicePropertyDeviceUID)
        return uid as String?
    }

    private func queryDeviceModelUID(deviceID: AudioDeviceID) -> String? {
        let uid = getCFStringDeviceProperty(
            deviceID: deviceID,
            selector: kAudioDevicePropertyModelUID)
        return uid as String?
    }

    func getDeviceModelUID(deviceID: AudioDeviceID) -> String? {
        guard deviceID != 0 else { return nil }
        if let cached = cachedAttributes(for: deviceID), cached.hasModelUID {
            return cached.modelUID
        }
        let modelUID = queryDeviceModelUID(deviceID: deviceID)
        updateCachedAttributes(for: deviceID) {
            $0.modelUID = modelUID
            $0.hasModelUID = true
        }
        return modelUID
    }

    func findAvailableDevice(uid: String, modelUID: String?) -> (id: AudioDeviceID, uid: String, name: String)?
    {
        if !uid.isEmpty, let found = availableDevices.first(where: { $0.uid == uid }) {
            return found
        }
        if let modelUID, !modelUID.isEmpty,
            let found = availableDevices.first(where: { getDeviceModelUID(deviceID: $0.id) == modelUID })
        {
            return found
        }
        return nil
    }

    private func rebindPrioritizedDevice(savedUID: String, newUID: String, newModelUID: String?) {
        prioritizedDevices.removeAll { $0.id == newUID && $0.id != savedUID }
        prioritizedDevices = prioritizedDevices.map { device in
            guard device.id == savedUID else { return device }
            return PrioritizedDevice(
                id: newUID, name: device.name, priority: device.priority, modelUID: newModelUID ?? device.modelUID)
        }
        savePrioritizedDevices()
    }

    private func updateCustomDeviceHints(deviceID: AudioDeviceID, uid: String, modelUID: String? = nil) {
        UserDefaults.standard.selectedAudioDeviceUID = uid
        UserDefaults.standard.selectedAudioDeviceModelUID = modelUID ?? getDeviceModelUID(deviceID: deviceID)
    }

    private func reconcileCustomDeviceAfterListChange() {
        let savedUID = UserDefaults.standard.selectedAudioDeviceUID ?? ""
        let savedModelUID = UserDefaults.standard.selectedAudioDeviceModelUID

        if let desired = findAvailableDevice(uid: savedUID, modelUID: savedModelUID) {
            if selectedDeviceID != desired.id {
                selectedDeviceID = desired.id
                if desired.uid != savedUID || savedModelUID == nil {
                    updateCustomDeviceHints(deviceID: desired.id, uid: desired.uid)
                }
                notifyDeviceChange()
            } else if savedModelUID == nil {
                updateCustomDeviceHints(deviceID: desired.id, uid: desired.uid)
            }
        } else if let currentID = selectedDeviceID, !isDeviceAvailable(currentID) {
            fallbackToDefaultDevice()
        }
    }

    deinit {
        idleNotificationDebounceWorkItem?.cancel()
        if let defaultInputDeviceListener {
            var defaultAddress = createPropertyAddress(selector: kAudioHardwarePropertyDefaultInputDevice)
            AudioObjectRemovePropertyListenerBlock(
                AudioObjectID(kAudioObjectSystemObject), &defaultAddress, .main, defaultInputDeviceListener
            )
        }
        if let deviceListListener {
            var devicesAddress = createPropertyAddress(selector: kAudioHardwarePropertyDevices)
            AudioObjectRemovePropertyListenerBlock(
                AudioObjectID(kAudioObjectSystemObject), &devicesAddress, .main, deviceListListener
            )
        }
        for (deviceID, listener) in dataSourceListeners {
            removeDataSourceListener(for: deviceID, listener: listener)
        }
    }

    private func createPropertyAddress(
        selector: AudioObjectPropertySelector,
        scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal,
        element: AudioObjectPropertyElement = kAudioObjectPropertyElementMain
    ) -> AudioObjectPropertyAddress {
        return AudioObjectPropertyAddress(
            mSelector: selector,
            mScope: scope,
            mElement: element
        )
    }

    private func getCFStringDeviceProperty(
        deviceID: AudioDeviceID,
        selector: AudioObjectPropertySelector,
        scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal
    ) -> CFString? {
        guard deviceID != 0 else { return nil }

        var address = createPropertyAddress(selector: selector, scope: scope)
        var propertySize = UInt32(MemoryLayout<CFString>.size)
        var property = "" as CFString

        let status = AudioObjectGetPropertyData(
            deviceID,
            &address,
            0,
            nil,
            &propertySize,
            &property
        )

        if status != noErr {
            logger.error(
                "Failed to get device property \(selector, privacy: .public) for device \(deviceID, privacy: .public): \(status, privacy: .public)"
            )
            return nil
        }

        return property
    }

    func getUInt32DeviceProperty(
        deviceID: AudioDeviceID,
        selector: AudioObjectPropertySelector,
        scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal
    ) -> UInt32? {
        guard deviceID != 0 else { return nil }

        var address = createPropertyAddress(selector: selector, scope: scope)
        var propertySize = UInt32(MemoryLayout<UInt32>.size)
        var property: UInt32 = 0

        let status = AudioObjectGetPropertyData(
            deviceID,
            &address,
            0,
            nil,
            &propertySize,
            &property
        )
        guard status == noErr else { return nil }
        return property
    }

    /// The MacBook's internal microphone is physically disconnected when the lid closes.
    /// A headset-jack microphone also uses the built-in codec, so transport alone cannot identify lid-dependent inputs.
    func isInternalMicrophone(_ deviceID: AudioDeviceID) -> Bool {
        guard deviceID != 0 else { return false }
        if let cached = cachedAttributes(for: deviceID)?.isInternalMicrophone {
            return cached
        }
        let isInternal = queryIsInternalMicrophone(deviceID: deviceID)
        updateCachedAttributes(for: deviceID) { $0.isInternalMicrophone = isInternal }
        return isInternal
    }

    private func queryIsInternalMicrophone(deviceID: AudioDeviceID, knownUID: String? = nil) -> Bool {
        guard
            getUInt32DeviceProperty(
                deviceID: deviceID,
                selector: kAudioDevicePropertyTransportType
            ) == kAudioDeviceTransportTypeBuiltIn
        else {
            return false
        }

        let uid = knownUID ?? queryDeviceUID(deviceID: deviceID)
        let dataSource = getUInt32DeviceProperty(
            deviceID: deviceID,
            selector: kAudioDevicePropertyDataSource,
            scope: kAudioDevicePropertyScopeInput
        )
        let internalMicrophoneSource = UInt32(kIOAudioSelectorControlSelectionValueInternalMicrophone)
        let externalMicrophoneSource = UInt32(kIOAudioSelectorControlSelectionValueExternalMicrophone)

        if dataSource == externalMicrophoneSource {
            return false
        }
        if dataSource == internalMicrophoneSource {
            return true
        }

        // Older Apple drivers may not implement data-source controls. Keep the known system
        // device UIDs only as a final compatibility fallback and fail open for unknown inputs.
        if uid == "BuiltInHeadphoneInputDevice" {
            return false
        }
        return uid == "BuiltInMicrophoneDevice"
    }

    func notifyDeviceChange() {
        NotificationCenter.default.post(name: NSNotification.Name("AudioDeviceChanged"), object: nil)
    }
}
