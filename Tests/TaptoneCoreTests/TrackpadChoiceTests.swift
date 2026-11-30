import TaptoneCore
import Testing

@Suite struct TrackpadChoiceTests {
    private static let builtIn = Trackpad(id: 1, isBuiltIn: true, name: Trackpad.builtInName)
    private static let bluetooth = Trackpad(id: 2, isBuiltIn: false, name: "Ana’s Magic Trackpad", serial: "C0:95:6D:04:49:CE")
    /// The same trackpad once its cable is in: another ID, another serial, another name.
    private static let cabled = Trackpad(id: 3, isBuiltIn: false, name: "Magic Trackpad", serial: "CC24283003E27CTBF")
    private static let second = Trackpad(id: 4, isBuiltIn: false, name: "Studio Trackpad", serial: "AA:BB:CC:DD:EE:FF")
    private static let saved = TrackpadChoice(bluetooth)

    @Test func automaticTakesTheBuiltInOneUnlessTheLidIsClosed() {
        let both = [Self.builtIn, Self.bluetooth]
        #expect(TrackpadChoice.automatic.order(among: both, lidClosed: false) == [Self.builtIn, Self.bluetooth])
        #expect(TrackpadChoice.automatic.order(among: both, lidClosed: true) == [Self.bluetooth, Self.builtIn])
        #expect(TrackpadChoice.automatic.order(among: [Self.bluetooth], lidClosed: false) == [Self.bluetooth])
        #expect(TrackpadChoice.automatic.order(among: [], lidClosed: false).isEmpty)
        #expect(TrackpadChoice.automatic.chosen(among: both, lidClosed: false) == nil)
    }

    @Test func aChosenTrackpadComesFirstWithTheRestBehindIt() {
        let both = [Self.builtIn, Self.bluetooth]
        #expect(Self.saved.order(among: both, lidClosed: false) == [Self.bluetooth, Self.builtIn])
        #expect(TrackpadChoice.builtIn.order(among: both, lidClosed: false) == [Self.builtIn, Self.bluetooth])
    }

    /// Switched off or left on the desk: the built-in one plays, and the choice says it isn't playing.
    @Test func aChosenTrackpadThatIsAwayFallsBackToAutomatic() {
        #expect(Self.saved.chosen(among: [Self.builtIn], lidClosed: false) == nil)
        #expect(Self.saved.order(among: [Self.builtIn], lidClosed: false) == [Self.builtIn])
        #expect(Self.saved.order(among: [], lidClosed: false).isEmpty)
    }

    /// Under a closed lid nobody can reach the built-in one, so an external one plays; alone, it still does.
    @Test func theBuiltInOneGivesWayUnderAClosedLid() {
        let both = [Self.builtIn, Self.bluetooth]
        #expect(TrackpadChoice.builtIn.chosen(among: both, lidClosed: true) == nil)
        #expect(TrackpadChoice.builtIn.order(among: both, lidClosed: true) == [Self.bluetooth, Self.builtIn])
        #expect(TrackpadChoice.builtIn.chosen(among: [Self.builtIn], lidClosed: true) == Self.builtIn)
    }

    /// A cable gives a Magic Trackpad another serial. With one external trackpad connected, it's the one.
    @Test func theOnlyExternalTrackpadIsTakenForTheSavedOne() {
        #expect(Self.saved.chosen(among: [Self.builtIn, Self.cabled], lidClosed: false) == Self.cabled)
        #expect(Self.saved.order(among: [Self.builtIn, Self.cabled], lidClosed: false) == [Self.cabled, Self.builtIn])
    }

    /// With two, only the serial can tell them apart.
    @Test func amongSeveralExternalTrackpadsOnlyTheSerialMatches() {
        let all = [Self.builtIn, Self.second, Self.bluetooth]
        #expect(Self.saved.chosen(among: all, lidClosed: false) == Self.bluetooth)
        let strangers = [Self.builtIn, Self.second, Self.cabled]
        #expect(Self.saved.chosen(among: strangers, lidClosed: false) == nil)
        #expect(Self.saved.order(among: strangers, lidClosed: false) == [Self.builtIn, Self.second, Self.cabled])
        // Without a serial, as when the registry doesn't give one, a lone external trackpad still matches.
        let unnamed = TrackpadChoice.external(serial: nil, name: "External Trackpad")
        #expect(unnamed.chosen(among: [Self.builtIn, Self.second], lidClosed: false) == Self.second)
        #expect(unnamed.chosen(among: all, lidClosed: false) == nil)
    }

    @Test func optionsListWhatIsConnected() {
        let options = TrackpadChoice.options(saved: .automatic, among: [Self.builtIn, Self.bluetooth])
        #expect(options.map(\.title) == ["Automatic", Trackpad.builtInName, "Ana’s Magic Trackpad"])
        #expect(options.map(\.choice) == [.automatic, .builtIn, Self.saved])
        #expect(TrackpadChoice.options(saved: .automatic, among: [Self.bluetooth]).map(\.choice) == [.automatic, Self.saved])
    }

    /// Where the registry gives no serials, names are all there is: each still gets its own row, and one can be chosen.
    @Test func trackpadsWithoutSerialsGoByName() {
        let first = Trackpad(id: 7, isBuiltIn: false, name: "External Trackpad")
        let second = Trackpad(id: 8, isBuiltIn: false, name: "External Trackpad 2")
        let all = [Self.builtIn, first, second]
        let choice = TrackpadChoice(second)
        #expect(choice.chosen(among: all, lidClosed: false) == second)
        let options = TrackpadChoice.options(saved: choice, among: all)
        #expect(options.filter { $0.choice == choice }.count == 1)
        #expect(Set(options.map(\.choice)).count == options.count)
        #expect(options.allSatisfy { !$0.isAway })
    }

    /// Two trackpads of one name get the end of their serials, so the rows can be told apart.
    @Test func twinsAreToldApartBySerial() {
        let twin = Trackpad(id: 5, isBuiltIn: false, name: "Magic Trackpad", serial: "DD55667788ZZ9XYZ")
        let options = TrackpadChoice.options(saved: .automatic, among: [Self.builtIn, Self.cabled, twin])
        #expect(options.map(\.title) == ["Automatic", Trackpad.builtInName, "Magic Trackpad (…CTBF)", "Magic Trackpad (…9XYZ)"])
        #expect(Set(options.map(\.id)).count == options.count)
        #expect(Set(options.map(\.choice)).count == options.count)
    }

    /// The saved choice is always one of the rows, so the setting never shows a blank selection.
    @Test func theSavedChoiceAlwaysHasARow() {
        let away = TrackpadChoice.options(saved: Self.saved, among: [Self.builtIn])
        #expect(away.map(\.title) == ["Automatic", Trackpad.builtInName, "Ana’s Magic Trackpad"])
        #expect(away.map(\.isAway) == [false, false, true])
        #expect(away.last?.choice == Self.saved)

        // Connected by cable: its row shows the cable's name and still carries the saved choice.
        let onCable = TrackpadChoice.options(saved: Self.saved, among: [Self.builtIn, Self.cabled])
        #expect(onCable.map(\.title) == ["Automatic", Trackpad.builtInName, "Magic Trackpad"])
        #expect(onCable.last?.choice == Self.saved)

        let among = TrackpadChoice.options(saved: Self.saved, among: [Self.builtIn, Self.second, Self.cabled])
        #expect(among.last?.title == "Ana’s Magic Trackpad")
        #expect(among.last?.isAway == true)
        #expect(among.filter { $0.choice == Self.saved }.count == 1)

        #expect(TrackpadChoice.options(saved: .builtIn, among: [Self.bluetooth]).map(\.choice).contains(.builtIn))
    }
}
