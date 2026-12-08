import Foundation
import Testing
@testable import AutoNoteCore

@Suite struct AudioStateSnapshotTests {
    private typealias Device = AudioStateSnapshot.Device
    private typealias Process = AudioStateSnapshot.Process

    private let speakers = AudioStateSnapshot.Device(id: 70, name: "MacBook Pro Speakers", uid: "BuiltInSpeakerDevice", transport: "builtin",
                                                     inputChannels: 0, outputChannels: 2, sampleRate: 48000, running: false)
    private let headset = AudioStateSnapshot.Device(id: 81, name: "Headset", uid: "xx-xx-xx-xx-xx-xx:input", transport: "bluetooth",
                                                    inputChannels: 1, outputChannels: 0, sampleRate: 16000, running: true)
    private let autonote = AudioStateSnapshot.Process(pid: 500, bundleID: "com.yutaokoshi.autonote", runningInput: true, runningOutput: false, devices: [81])

    private func state(devices: [AudioStateSnapshot.Device]? = nil, processes: [AudioStateSnapshot.Process]? = nil,
                       input: UInt32? = 81, output: UInt32? = 70) -> AudioStateSnapshot {
        AudioStateSnapshot(devices: devices ?? [speakers, headset], processes: processes ?? [autonote], defaultInput: input, defaultOutput: output)
    }

    @Test func nothingChangedSaysNothing() {
        #expect(state().changes(since: state()).isEmpty)
    }

    @Test func aMeetingAppOpeningTheDevicesIsOneLinePerFact() {
        let zoom = Process(pid: 900, bundleID: "us.zoom.xos", runningInput: true, runningOutput: true, devices: [81, 70])
        var playing = speakers; playing.running = true
        let changes = state(devices: [playing, headset], processes: [autonote, zoom]).changes(since: state())
        #expect(changes == [
            "device #70 \"MacBook Pro Speakers\": now running",
            "process opened audio: us.zoom.xos pid 900 running input+output on #81,#70",
        ])
    }

    @Test func rateChannelAndDefaultChangesAreNamed() {
        var hfp = headset; hfp.sampleRate = 24000; hfp.inputChannels = 2; hfp.hogPID = 900
        let changes = state(devices: [speakers, hfp], input: 70).changes(since: state())
        #expect(changes.count == 2)
        #expect(changes[0].hasPrefix("default input: #81 \"Headset\" bluetooth") && changes[0].contains("-> #70 \"MacBook Pro Speakers\""))
        #expect(changes[1] == "device #81 \"Headset\": sample rate 16000 -> 24000 Hz, input channels 1 -> 2, hog none -> pid 900")
    }

    @Test func devicesAndProcessesComingAndGoingAreNamed() {
        let virtual = Device(id: 99, name: "ZoomAudioDevice", uid: "zoom.us.zoomaudiodevice.001", manufacturer: "Zoom Video Communications, Inc.",
                             transport: "virtual", inputChannels: 2, outputChannels: 2, sampleRate: 48000, running: false)
        let added = state(devices: [speakers, headset, virtual]).changes(since: state())
        #expect(added == ["device added: #99 \"ZoomAudioDevice\" virtual in=2ch out=2ch 48000Hz idle uid=zoom.us.zoomaudiodevice.001 by \"Zoom Video Communications, Inc.\""])
        let gone = state(devices: [speakers], processes: [], input: nil).changes(since: state())
        #expect(gone.contains { $0.hasPrefix("device removed: #81 \"Headset\"") })
        #expect(gone.contains("process closed audio: com.yutaokoshi.autonote pid 500 running input on #81"))
        var stopped = autonote; stopped.runningInput = false
        #expect(state(processes: [stopped]).changes(since: state())
                == ["process changed: com.yutaokoshi.autonote pid 500 open, not running on #81 (was: com.yutaokoshi.autonote pid 500 running input on #81)"])
    }

    @Test func theFullListNamesDefaultsDevicesAndRunningProcessesFirst() {
        let idle = Process(pid: 10, bundleID: "", runningInput: false, runningOutput: false)
        let lines = state(processes: [idle, autonote]).lines()
        #expect(lines[0].hasPrefix("default input: #81 \"Headset\""))
        #expect(lines[1].hasPrefix("default output: #70 "))
        #expect(lines[2] == "devices (2):")
        #expect(lines[5] == "processes with audio open: 2, running: 1")
        #expect(lines[6] == "  com.yutaokoshi.autonote pid 500 running input on #81")
        #expect(lines[7] == "  (no bundle id) pid 10 open, not running")
    }

    @Test func anAggregateShowsWhichDevicesItRuns() {
        // What `AVAudioEngine` makes for a microphone: the default input and the default output in one device.
        var aggregate = Device(id: 127, name: "CADefaultDeviceAggregate-500-0", uid: "CADefaultDeviceAggregate-500-0", transport: "aggregate",
                               inputChannels: 1, outputChannels: 2, sampleRate: 48000, running: true, subDevices: [81, 70])
        #expect(aggregate.line == "#127 \"CADefaultDeviceAggregate-500-0\" aggregate in=1ch out=2ch 48000Hz running made of #81,#70 uid=CADefaultDeviceAggregate-500-0")
        let before = state(devices: [speakers, headset, aggregate])
        aggregate.subDevices = [81]
        #expect(state(devices: [speakers, headset, aggregate]).changes(since: before)
                == ["device #127 \"CADefaultDeviceAggregate-500-0\": made of #81,#70 -> #81"])
    }

    @Test func bluetoothAddressesAreMasked() {
        #expect(AudioStateSnapshot.maskAddresses("AC-90-85-12-ab-CD:input") == "xx-xx-xx-xx-xx-xx:input")
        #expect(AudioStateSnapshot.maskAddresses("00:11:22:33:44:55") == "xx-xx-xx-xx-xx-xx")
        #expect(AudioStateSnapshot.maskAddresses("BuiltInMicrophoneDevice") == "BuiltInMicrophoneDevice")
        #expect(AudioStateSnapshot.maskAddresses("AppleUSBAudioEngine:Jabra:Link 380:00A1B2:1") == "AppleUSBAudioEngine:Jabra:Link 380:00A1B2:1")
    }

    @Test func anUnnamedTransportIsShownByItsFourCharacters() {
        #expect(AudioStateSnapshot.transportName(nil) == "unknown")
        #expect(AudioStateSnapshot.transportName(0x626C746E) == "builtin")      // 'bltn'
        #expect(AudioStateSnapshot.transportName(0x68646D69) == "'hdmi'")
    }
}
