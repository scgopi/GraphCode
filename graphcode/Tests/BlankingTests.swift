import Foundation
import Testing

@testable import graphcode

/// Keys and passwords never get into what is stored for searching. All of them are made up.
@Suite
struct BlankingTests {
  private static func made(_ count: Int) -> String {
    String(String(repeating: "aB3dE6gH9jK2mN5p", count: 8).prefix(count))
  }

  // GitHub refuses a push with a whole key in it, also a made up one.
  private static let letters = "QWERTYUIOPASDFGH"
  private static let digits = "0123456789abcdef"

  /// A text, and the part of it that must be gone.
  private static let secrets: [(text: String, secret: String)] = [
    ("use sk-ant-api03-\(made(40)) for it", made(40)),
    ("sk-proj-\(made(30))", made(30)),
    ("sk_live_\(made(24))", made(24)),
    ("ghp_\(made(36)).", made(36)),
    ("github_pat_\(made(40))", made(40)),
    ("glpat-\(made(20))", made(20)),
    ("npm_\(made(36))", made(36)),
    ("hf_\(made(30))", made(30)),
    ("AKIA\(letters)", letters),
    ("AIza\(made(35))", made(35)),
    ("xoxb-123456789012-\(made(24))", made(24)),
    ("eyJhbGciOiJIUzI1NiJ9.eyJzdWIiOiIxMjM0In0.\(made(30))", made(30)),
    (
      "-----BEGIN OPENSSH PRIVATE KEY-----\nlineone\nlinetwo\n-----END OPENSSH PRIVATE KEY-----",
      "linetwo"
    ),
    ("-----BEGIN PRIVATE KEY-----\nneverclosed", "neverclosed"),
    ("password: hunter2", "hunter2"),
    ("Password = correct horse battery staple", "battery"),
    ("password:\nhunter2", "hunter2"),
    ("seed phrase: apple river stone", "river"),
    ("DB_PASSWORD='two words'", "words"),
    ("export MY_API_TOKEN=abcd", "abcd"),
    (#"{"apiKey": "abc\"def"}"#, "def"),
    (#"{"client_secret":"plainwords"}"#, "plainwords"),
    ("auth_key := qwerty", "qwerty"),
    ("login --password swordfish now", "swordfish"),
    ("login --api-key 'two words'", "words"),
    ("the password is Sword5fish", "Sword5fish"),
    ("I changed the token to x9!x9!", "x9!x9!"),
    ("Authorization: Bearer abcdefghijklmnop", "abcdefghijklmnop"),
    ("curl -H 'Authorization: Basic dXNlcjpwYXNzd29yZA=='", "dXNlcjpwYXNzd29yZA"),
    ("postgres://gardener:rosebush@db.test/plants", "rosebush"),
    ("it is \(made(44)) I think", made(44)),
    (#"{\"password\": \"rosebush\"}"#, "rosebush"),
    (#"{\"apiKey\": \"rosebush\", \"a\": 1}"#, "rosebush"),
    ("**API key**: rosebush", "rosebush"),
    ("`token`: `rosebush`", "rosebush"),
    ("Authorization: rosebush", "rosebush"),
    ("Authorization: token rosebush", "rosebush"),
    ("Cookie: a=1; session=rosebush", "rosebush"),
    ("Set-Cookie: session=rosebush; Path=/", "rosebush"),
    ("X-Auth-Token: rosebush", "rosebush"),
    ("it is \(made(12))/N5paB3d+6gH9jK2mN5/\(made(8))", made(8)),
    ("AccountKey=aB3dE6gH9jK2/N5paB3d+6gH9j==;", "N5paB3d"),
    ("aB3dE6gH9jK2mN5paB3dE6gH9jK2mN5paB3d\nQ7rS8tU9", "Q7rS8tU9"),
    ("shpat_\(digits)\(digits)", digits),
    ("dapi\(digits)\(digits)", digits),
    ("key-\(digits)\(digits)", digits),
    ("dor_v1_0123456789abcdef", "0123456789abcdef"),
    ("hvs.ABCDEFGHIJKL", "ABCDEFGHIJKL"),
    ("tvly-ABCDEFGHIJKL", "ABCDEFGHIJKL"),
    ("AGE-SECRET-KEY-1QPZRY9X8GF2TVDW0", "9X8GF2TVDW0"),
    ("0x\(String(repeating: "0a1b2c3d", count: 8))", "0a1b2c3d"),
    ("the token 0123456789abcdef0123456789abcdef", "0123456789abcdef"),
    ("https://hooks.slack.com/services/T0/B0/rosebush", "rosebush"),
    ("https://discord.com/api/webhooks/123/rosebush", "rosebush"),
    ("https://rosebushrosebush@errors.test/1", "rosebush"),
    ("https://garden.test/a?page=2&sig=rosebush", "rosebush"),
    ("https://garden.test/a?api_key=rosebush&b=1", "rosebush"),
    ("postgres://gardener:ro@se@db.test/plants", "se@"),
    ("postgres://gardener:ro/sebush@db.test/plants", "sebush"),
    ("setenv API_TOKEN rosebush", "rosebush"),
    ("set -x API_TOKEN rosebush", "rosebush"),
    ("sshpass -p rosebush ssh garden", "rosebush"),
    ("mysql -u root -prosebush plants", "rosebush"),
    ("curl -u gardener:rosebush https://garden.test", "rosebush"),
    ("security add-generic-password -a me -w rosebush", "rosebush"),
    ("machine garden.test login me password rosebush", "rosebush"),
    ("  password rosebush\n", "rosebush"),
    ("token = two words", "words"),
    ("token: “two words”", "words"),
    ("credentials: gardener / rosebush", "rosebush"),
    ("password: |\n  rosebush\nnext: 1", "rosebush"),
    ("recovery phrase:\n1. apple\n2. river\n3. stone", "stone"),
    ("Recovery codes\n- 1111\n- 2222", "2222"),
    ("my password is rosebush", "rosebush"),
    ("my seed phrase is apple river stone", "stone"),
    ("the password `rosebush` works", "rosebush"),
    ("API key\nrose1234bush", "rose1234bush"),
    ("pw: rosebush", "rosebush"),
    ("GITHUB_PAT=rosebush", "rosebush"),
    ("PIN: 4711", "4711"),
    ("Kennwort: rosebush", "rosebush"),
    ("contraseña: rosebush", "rosebush"),
    ("password：rosebush", "rosebush"),
    ("mot de passe : rosebush", "rosebush"),
    ("<password>rosebush</password>", "rosebush"),
    ("<apiKey id=\"1\">rosebush</apiKey>", "rosebush"),
    ("<key>API_TOKEN</key>\n  <string>rosebush</string>", "rosebush"),
    (#"<input name="password" value="rosebush">"#, "rosebush"),
    (#"{"name": "DB_PASSWORD", "value": "rosebush"}"#, "rosebush"),
    ("- name: API_TOKEN\n  value: rosebush", "rosebush"),
    (#"os.environ["API_TOKEN"] = "rosebush""#, "rosebush"),
    ("process.env['DB_PASSWORD']='rosebush'", "rosebush"),
    (#"ENV["SECRET_KEY"] = "rosebush""#, "rosebush"),
    ("define('DB_PASSWORD', 'rosebush')", "rosebush"),
    (#"if token != "rosebush" {"#, "rosebush"),
    ("password:\n```\nrosebush\n```", "rosebush"),
    ("Token\n```sh\nrosebush\n```", "rosebush"),
    ("gh secret set API_TOKEN --body rosebush", "rosebush"),
    ("gh secret set API_TOKEN -b\"rosebush\"", "rosebush"),
    ("_authToken a3f9c27be1d04586", "a3f9c27be1d04586"),
    ("docker login -u me -p rosebush", "rosebush"),
    ("redis-cli -h garden -a rosebush", "rosebush"),
    ("Passwort lautet rosebush", "rosebush"),
    ("the key \(String(repeating: "0a1b2c3d", count: 8)) works", "0a1b2c3d"),
    ("sk-abc123def456", "abc123def456"),
    ("EAAA\(made(20))", made(20)),
    ("| password | rosebush |", "rosebush"),
    ("your code is 482913", "482913"),
    ("Bearer abc123", "abc123"),
    ("sk-ant-api03-\(made(20))\n\(made(20))", made(20)),
    ("recovery codes:\n1a2b3-c4d5e\n9f8e7-d6c5b", "9f8e7"),
  ]

  @Test(arguments: secrets.indices)
  func aSecretIsGone(_ index: Int) {
    let (text, secret) = Self.secrets[index]
    let blanked = Blanking.blanked(text)
    #expect(!blanked.contains(secret))
    #expect(blanked.contains(Blanking.hidden))
  }

  @Test
  func theWordsAroundASecretStay() {
    #expect(
      Blanking.blanked("Put TOKEN=abcd1234 into the file, then start")
        == "Put TOKEN=[hidden] into the file, then start")
    #expect(
      Blanking.blanked("postgres://gardener:rosebush@db.test/plants")
        == "postgres://gardener:[hidden]@db.test/plants")
  }

  @Test(arguments: [
    "The password is wrong, and the token was lost",
    "Commit d954c307ab1726566dd61f47d0f9c1dadeba51729 is in main",
    "Loop 6990DCEA-7B08-4052-A232-5AB1BC3CBE0F wrote",
    "See /Volumes/Garden/plans/beta11/FIRST-MESSAGE-TOOLS.md, line 12",
    "loopsFoundByContentsAreCutAndMailStaysInView passed",
    "https://garden.test/issues/1138?tab=2",
    "A task: water the roses at 10:30, then a key to the shed",
    "Save 597.9M tokens and sketch the ski-jump",
    "The code is 12 lines, and the key to it is simple",
    "The password is kept in the list",
    "The password was not stored, and the PIN pad is broken",
    "git@github.com:garden/roses.git and https://garden.test:8080/a/b",
    "Pass the salt; the spatula and the pattern passed all 28 tests",
    "aTaskThatIsStoppedInTheMiddleGoesOnWhereItWas2 is green",
    "worktrees/search-contents/graphcode/Sources/Features/QuickSearch/SearchIndex",
  ])
  func ordinaryWordsStay(_ text: String) {
    #expect(Blanking.blanked(text) == text)
  }

  @Test
  func everyPatternIsARule() {
    #expect(Blanking.ruleCount == Blanking.patterns.count)
  }

  @Test(.timeLimit(.minutes(1)))
  func aLongTextDoesNotTakeForever() {
    let texts = [
      String(repeating: "a", count: 200_000), String(repeating: "aB3_", count: 50_000),
      String(repeating: "token ", count: 30_000), String(repeating: "x:", count: 100_000),
      String(repeating: "-----BEGIN PRIVATE KEY----- ", count: 5_000),
      String(repeating: "password=\"", count: 20_000), String(repeating: "a.", count: 100_000),
      String(repeating: "aB3/", count: 50_000), String(repeating: "://a:b", count: 30_000),
      String(repeating: "recovery phrase:\n1. a\n", count: 8_000),
      String(repeating: "mysql ", count: 30_000), String(repeating: "security ", count: 20_000),
      String(repeating: "password: |\n  a\n", count: 10_000),
      String(repeating: "set -x ", count: 30_000), String(repeating: "\\\"token", count: 20_000),
      String(repeating: "<token ", count: 20_000), String(repeating: "token```a\n", count: 10_000),
      String(repeating: "name: token ", count: 15_000), String(repeating: "docker ", count: 30_000),
      String(repeating: " -u a", count: 40_000), String(repeating: "?key_", count: 40_000),
    ]
    for text in texts {
      let start = ContinuousClock.now
      _ = Blanking.blanked(text)
      #expect(ContinuousClock.now - start < .seconds(3), "\(text.prefix(12))")
    }
  }
}
