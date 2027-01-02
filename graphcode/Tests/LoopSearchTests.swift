import Foundation
import Testing

@testable import graphcode

/// Which loops ⌘K finds by their contents, in which order, and the line that says why.
@Suite
struct LoopSearchTests {
  private func loop(
    _ title: String, goal: String = "", task: String = "", result: String = "",
    summary: String = "", attributes: [String] = [], project: String = "garden",
    needsHuman: Bool = false, age: Double = 0
  ) -> LoopSearch.Candidate {
    LoopSearch.Candidate(
      title: title, attributes: attributes, project: project,
      texts: [
        .init(place: .goal, text: goal), .init(place: .firstTask, text: task),
        .init(place: .result, text: result), .init(place: .summary, text: summary),
      ].filter { !$0.text.isEmpty },
      needsHuman: needsHuman, createdAt: Date(timeIntervalSince1970: 1_000_000 - age))
  }

  private func titles(_ query: String, _ loops: [LoopSearch.Candidate]) -> [String] {
    LoopSearch(loops).find(query).matches.map { loops[$0.index].title }
  }

  private func line(_ query: String, _ loops: [LoopSearch.Candidate]) -> LoopSearch.Line? {
    let found = LoopSearch(loops).find(query)
    return found.matches.first.flatMap(found.line)
  }

  private func marked(_ line: LoopSearch.Line?) -> [String] {
    guard let line else { return [] }
    return line.marks.map { String(line.text[$0]) }
  }

  // MARK: - Order

  @Test
  func aNameComesBeforeAGoalAndAGoalBeforeTheProject() {
    let loops = [
      loop("Shed", project: "tulips"), loop("Bulbs", goal: "Plant the tulips"),
      loop("Spring tulips"), loop("Tulips"),
    ]
    #expect(titles("tulips", loops) == ["Tulips", "Spring tulips", "Bulbs", "Shed"])
  }

  @Test
  func aKindOrAStateComesBeforeContents() {
    let loops = [loop("A", goal: "Keep it running"), loop("B", attributes: ["Goal", "RUNNING"])]
    #expect(titles("running", loops) == ["B", "A"])
  }

  @Test
  func severalWordsMayStandApartInANameAndInAGoal() {
    let loops = [loop("Water", goal: "The pump in the yard leaks"), loop("Yard pump")]
    #expect(titles("pump yard", loops) == ["Yard pump", "Water"])
  }

  @Test
  func allWordsHaveToBeInTheSameText() {
    let loops = [loop("A", goal: "Fix the pump", result: "The yard is dry")]
    #expect(titles("pump yard", loops).isEmpty)
  }

  @Test
  func wordsBesideEachOtherComeBeforeWordsApart() {
    let loops = [
      loop("Apart", goal: "A map of every road"), loop("Together", goal: "Draw the road map"),
    ]
    #expect(titles("road map", loops) == ["Together", "Apart"])
  }

  @Test
  func theStartOfAWordComesBeforeItsMiddle() {
    let loops = [loop("Middle", goal: "Climb the ladder"), loop("Start", goal: "Add a bench")]
    #expect(titles("add", loops) == ["Start", "Middle"])
  }

  @Test
  func whatThePersonAskedComesBeforeWhatTheLoopAnswered() {
    let loops = [
      loop("Answer", result: "The fence is done"), loop("Asked", task: "Paint the fence"),
    ]
    #expect(titles("fence", loops) == ["Asked", "Answer"])
  }

  @Test
  func equalLoopsAreOrderedByNeedThenAgeThenName() {
    let loops = [
      loop("B", goal: "fence", age: 5), loop("A", goal: "fence", age: 5),
      loop("New", goal: "fence"), loop("Asks", goal: "fence", needsHuman: true, age: 9),
    ]
    #expect(titles("fence", loops) == ["Asks", "New", "A", "B"])
  }

  @Test
  func aLoopIsFoundOnceWithItsBestPlace() {
    let loops = [loop("A", goal: "Paint the fence", result: "The fence is painted")]
    #expect(titles("fence", loops) == ["A"])
    #expect(line("fence", loops)?.place == .goal)
  }

  @Test
  func nothingTypedFindsNothing() {
    #expect(titles("  \n", [loop("A", goal: "b")]).isEmpty)
  }

  @Test
  func oneLetterIsLookedForInNamesOnly() {
    #expect(titles("f", [loop("Fern"), loop("Oak", goal: "fence")]) == ["Fern"])
  }

  // MARK: - The line

  @Test
  func aLoopFoundByItsNameHasNoLine() {
    let loops = [loop("Fence", goal: "Paint the fence")]
    #expect(LoopSearch(loops).find("fence").matches.map(\.step) == [.nameStart])
    #expect(line("fence", loops) == nil)
  }

  @Test
  func theLineMarksEveryWordAsItIsWritten() {
    let line = self.line("map road", [loop("A", goal: "Draw the Road map,\n\n then RoAd signs")])
    #expect(line?.text == "Draw the Road map, then RoAd signs")
    #expect(marked(line) == ["Road", "map", "RoAd"])
  }

  @Test
  func theLineOfALongTextBeginsShortlyBeforeTheMatch() throws {
    let text =
      String(repeating: "Dig the bed and rake it. ", count: 400) + "Then order the gravel today."
    let line = try #require(self.line("gravel", [loop("A", goal: text)]))
    #expect(line.text.hasPrefix("…"))
    #expect(line.text.count <= 200)
    #expect(marked(line) == ["gravel"])
    #expect(line.text.distance(from: line.text.startIndex, to: line.marks[0].lowerBound) < 32)
  }

  @Test
  func aTextWithItsMatchNearTheBeginningIsNotCut() {
    let goal = "Join the five parts and run all tests"
    #expect(line("tests", [loop("A", goal: goal)])?.text == goal)
  }

  @Test
  func theLineShowsThePlaceWhereTheWordsAreTogether() {
    let text =
      "The road is wet. " + String(repeating: "Dig the bed. ", count: 60) + "Draw the road map."
    let line = self.line("road map", [loop("A", goal: text)])
    #expect(marked(line) == ["road", "map"])
  }

  @Test
  func theLineShowsWordsThatStandCloseThoughNotSideBySide() {
    let text =
      "The road is wet. " + String(repeating: "Dig the bed. ", count: 60)
      + "Draw a map of the road."
    #expect(marked(line("road map", [loop("A", goal: text)])) == ["map", "road"])
  }

  @Test
  func accentsAndCaseDoNotMatter() {
    #expect(marked(line("CAFE", [loop("A", goal: "Open the café")])) == ["café"])
  }

  @Test
  func signsOfMarkdownAreKeptAsPlainText() {
    let goal = "a **[link](https://x.test)**"
    #expect(line("link", [loop("A", goal: goal)])?.text == goal)
  }

  // MARK: - One wrong letter

  private let typed = ["greenhose", "grenhouse", "greennhouse", "greehnouse", "greenhoise"]

  @Test(arguments: [0, 1, 2, 3, 4])
  func oneWrongLetterFindsTheLoopAndMarksTheRealWord(_ which: Int) {
    let loops = [
      loop("Glass", goal: "Heat the Greenhouse"), loop("Other", goal: "Paint the fence"),
    ]
    #expect(titles(typed[which], loops) == ["Glass"])
    #expect(marked(line(typed[which], loops)) == ["Greenhouse"])
  }

  @Test
  func aWrongLetterInANameIsForgivenToo() {
    #expect(titles("grenhouse", [loop("Greenhouse")]) == ["Greenhouse"])
  }

  @Test
  func aWordStillBeingTypedIsForgivenAsWell() {
    #expect(titles("grenho", [loop("A", goal: "Heat the greenhouse")]) == ["A"])
  }

  @Test
  func nothingIsForgivenWhileAnythingIsFound() {
    let loops = [loop("A", goal: "Plant the hedge"), loop("B", goal: "Use the wedge")]
    #expect(titles("hedge", loops) == ["A"])
    #expect(
      titles("hedge", [loop("B", goal: "Use the wedge"), loop("C", project: "hedge")]) == ["C"])
  }

  @Test
  func twoWrongLettersShortWordsAndNumbersAreNotForgiven() {
    let loops = [loop("A", goal: "Heat the greenhouse, see 1138, and cut the oak")]
    #expect(titles("grinhoise", loops).isEmpty)
    #expect(titles("oat", loops).isEmpty)
    #expect(titles("1139", loops).isEmpty)
  }

  @Test
  func onlyTheWordThatIsNowhereIsForgiven() {
    let loops = [loop("A", goal: "Heat the greenhouse"), loop("B", goal: "Heal the greenhouse")]
    #expect(titles("heat grenhouse", loops) == ["A"])
  }

  // MARK: - Cut

  @Test
  func onlyLoopsFoundByContentsAreCut() {
    let loops =
      (0..<9).map { loop("Fence \($0)") } + (0..<8).map { loop("Oak \($0)", goal: "fence") }
    let found = LoopSearch(loops).find("fence")
    let short = found.shown(all: false)
    #expect(short.matches.filter { $0.step == .contents }.count == 6)
    #expect(short.matches.filter { $0.step == .nameStart }.count == 9)
    #expect(short.hidden == 2)
    let all = found.shown(all: true)
    #expect(all.matches == found.matches)
    #expect(all.hidden == 0)
  }

  @Test
  func oneLoopMoreIsShownRatherThanALineThatSaysSo() {
    let loops = (0..<7).map { loop("Oak \($0)", goal: "fence") }
    let short = LoopSearch(loops).find("fence").shown(all: false)
    #expect(short.matches.count == 7)
    #expect(short.hidden == 0)
  }

  // MARK: - Twenty searches a person would type

  private var garden: [LoopSearch.Candidate] {
    [
      loop(
        "RivalWatch", task: "Find out how Birch could compete with us, https://example.test/birch"),
      loop("Counting", task: "Is there a way to learn the number of active visitors in the park?"),
      loop("WakeUp", goal: "After a reboot of the pump some timers do not start again"),
      loop(
        "Invoices",
        task: "Read the notes and say what is still missing, by supplier. File the receipts."),
      loop("SeedCompare", task: "What is the yield comparison of Oak 5 and Elm?"),
      loop("TinyModel", task: "Build a shed of 2B parts, smaller than the one from last year"),
      loop("VisitorNumbers", task: "Check the visits with Cloudgate or the counter at the gate"),
      loop(
        "MowerSupport", task: "The mower is installed in this shed. Support it like the others."),
      loop("FarAway", task: "You are the lead. Issue: remote plots and the garden hub"),
      loop("Clips", task: "Make a plant copyable and paste it anywhere"),
      loop("AsksNobody", goal: "git add and git commit in a plot of its own no longer ask"),
      loop("FirstWord", goal: "A first question that needs WorkBee gets its answer at once"),
      loop("Speed", goal: "Compare the new sprinkler in water use and speed"),
      loop("OneBar", goal: "Make request 77 ready", result: "The title row is right again"),
      loop("Letters", goal: "How can gardeners talk to each other from the shed and the house"),
      loop("NewPage", goal: "Build the new side page", summary: "Taking out the minimap"),
      loop("Ship", goal: "Publish the spring catalogue", summary: "Waiting for notarization"),
      loop("SeedScout", goal: "Look at the seed registry: license, size, tests"),
      loop("Numbers", goal: "Counting visitors: the switch to opt out of telemetry stays"),
      loop("Fruit", task: "Plan the strawberries"),
    ]
  }

  @Test(arguments: [
    ("birch", "RivalWatch"), ("active visitors", "Counting"), ("reboot", "WakeUp"),
    ("receipts missing supplier", "Invoices"), ("yield comparison", "SeedCompare"),
    ("2B parts", "TinyModel"), ("cloudgate visits", "VisitorNumbers"),
    ("mower installed", "MowerSupport"), ("garden hub", "FarAway"), ("paste plant", "Clips"),
    ("git add", "AsksNobody"), ("workbee", "FirstWord"), ("sprinkler water", "Speed"),
    ("title row", "OneBar"), ("talk to each other", "Letters"), ("minimap", "NewPage"),
    ("notarization", "Ship"), ("seed license", "SeedScout"), ("telemetry opt out", "Numbers"),
    ("strawbery", "Fruit"),
  ])
  func aSearchWithWordsThatAreNotInTheNameFindsTheLoopFirst(_ query: String, _ name: String) {
    #expect(titles(query, garden).first == name)
  }

  // MARK: - Chats

  private func chatting(_ title: String, _ said: String? = nil, rank: Int = 0, goal: String = "")
    -> LoopSearch.Candidate
  {
    LoopSearch.Candidate(
      title: title, attributes: [], project: "roses",
      texts: [.init(place: .goal, text: goal)], needsHuman: false, createdAt: .distantPast,
      said: said.map { .init(text: .init(place: .person, text: $0), rank: rank) })
  }

  @Test
  func whatWasSaidComesAfterTheLoopsOwnWordsInTheOrderOfTheIndex() {
    let found = LoopSearch([
      chatting("A"), chatting("B", "about roses", rank: 1), chatting("C", "Roses first"),
      chatting("D", goal: "Cut the roses"), chatting("Roses"),
    ]).find("roses")
    #expect(found.matches.map(\.index) == [4, 3, 2, 1, 0])
    #expect(found.matches.map(\.step) == [.nameStart, .contents, .chat, .chat, .project])
    #expect(found.line(of: found.matches[2])?.place == .person)
    #expect(found.line(of: found.matches[2])?.text == "Roses first")
  }

  @Test
  func chatsAndContentsAreCutTogether() {
    let all =
      (0..<5).map { chatting("G\($0)", goal: "tulips") }
      + (0..<5).map { chatting("C\($0)", "tulips", rank: $0) }
    let (shown, hidden) = LoopSearch(all).find("tulips").shown(all: false)
    #expect(shown.count == 6)
    #expect(hidden == 4)
  }

  @Test
  func nothingIsForgivenWhenAChatHoldsTheWord() {
    let found = LoopSearch([chatting("Notarization"), chatting("B", "notarisation")])
      .find("notarisation")
    #expect(found.matches.map(\.index) == [1])
  }

  @Test
  func theExcerptOfALongMessageShowsTheWords() {
    let long = String(repeating: "green ", count: 500) + "the blue-roses stand " + after
    let excerpt = LoopSearch.excerpt(of: long, for: "ROSES blue")
    #expect(excerpt.count < 170)
    #expect(excerpt.contains("blue-roses"))
    #expect(LoopSearch.holds(excerpt, "blue ros"))
    #expect(!LoopSearch.holds(excerpt, "blue roads"))
    #expect(!LoopSearch.holds(excerpt, " "))
  }

  private var after: String { String(repeating: "red ", count: 500) }
}
