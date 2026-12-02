import Foundation

final class SpmHub: SignalRHub {
    func onConnected(connectionId: String) {}
    func onDisconnected(connectionId: String) {}

    func invoke(target: String, arguments: [Any], connectionId: String) -> HubInvocationOutcome {
        switch target.lowercased() {
        case "getdevicename":
            return .json(HubJSON.string(""))
        case "setspeechmikerecording":
            return .void
        default:
            return .error("Method '\(target)' does not exist on SpmHub.")
        }
    }
}

final class PedalHub: SignalRHub {
    func onConnected(connectionId: String) {}
    func onDisconnected(connectionId: String) {}

    func invoke(target: String, arguments: [Any], connectionId: String) -> HubInvocationOutcome {
        switch target.lowercased() {
        case "getdevicename":
            return .json(HubJSON.string(""))
        default:
            return .error("Method '\(target)' does not exist on PedalHub.")
        }
    }
}

final class DvrHub: SignalRHub {
    func onConnected(connectionId: String) {}
    func onDisconnected(connectionId: String) {}

    func invoke(target: String, arguments: [Any], connectionId: String) -> HubInvocationOutcome {
        switch target.lowercased() {
        case "getconnecteddevices":
            return .json(HubJSON.emptyArray())
        case "getaudiofiles":
            return .json(HubJSON.emptyArray())
        case "getfilecontent":
            return .json(HubJSON.string(""))
        case "removefile":
            return .json(HubJSON.bool(false))
        default:
            return .error("Method '\(target)' does not exist on DvrHub.")
        }
    }
}
