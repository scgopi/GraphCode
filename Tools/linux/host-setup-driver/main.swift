import Foundation
@testable import GraphcodeKit
let data = Data(#"""
{"nodes":[{"goal":{"summary":"STAYS-BUSY","skipsUnchangedWorkspace":false,"pollIntervalSeconds":60,"metricDirection":"maximize"},"sessionRestarts":0,"attachments":[],"title":"Busy","createdAt":819990962.2320293,"loopType":"goalBased","id":"BF048789-8DA9-484A-AEF6-19A4CBBEC5B6","backend":"claudeCode","pilotState":"notPiloted","metricHistory":[],"state":{"running":{}},"pausesBeforeWritesOnly":false},{"sessionRestarts":0,"attachments":[],"title":"Group","subGraph":{"project":{"path":"Group-subgraph","name":"Group","lastOpenedAt":819990962.2623562},"mailroom":[{"body":"@Inner: over, Mac to a loop 0001","wasWritten":true,"at":819990966.5988146,"kind":"letter","id":1,"topic":"direct","author":"a human"},{"body":"@Inner: over, Mac to a loop 0002","wasWritten":true,"at":819990977.1981432,"kind":"letter","id":2,"topic":"direct","author":"a human"},{"body":"@Inner: over, Mac to a loop 0003","wasWritten":true,"at":819990980.2263124,"kind":"letter","id":3,"topic":"direct","author":"a human"},{"body":"@Inner: over, Mac to a loop 0004","wasWritten":true,"at":819990983.2519104,"kind":"letter","id":4,"topic":"direct","author":"a human"},{"body":"@Inner: over, Mac to a loop 0005","wasWritten":true,"at":819990986.2781003,"kind":"letter","id":5,"topic":"direct","author":"a human"}],"nodes":[{"goal":{"skipsUnchangedWorkspace":false,"summary":"waits for mail","metricDirection":"maximize","pollIntervalSeconds":60},"sessionRestarts":0,"attachments":[],"title":"Inner","createdAt":819990962.2814857,"loopType":"goalBased","id":"5EB8F4A0-8973-4DE5-94A2-9D15C7766738","backend":"claudeCode","pilotState":"notPiloted","metricHistory":[],"state":{"idle":{}},"pausesBeforeWritesOnly":false}],"edges":[],"id":"694EAA9C-4FCD-42BE-8C05-73C3DDD459DC"},"createdAt":819990962.262357,"loopType":"proactive","id":"CACF27FA-C37F-44B3-9DB0-3FC1840A9B43","backend":"claudeCode","pilotState":"piloted","metricHistory":[],"state":{"idle":{}},"pausesBeforeWritesOnly":false}],"savedMail":{"followUps":[{"text":"[graphcode] a letter that waits for the busy loop","recorded":true,"nodeID":"BF048789-8DA9-484A-AEF6-19A4CBBEC5B6","resumesIfAbsent":false,"id":"53619EDE-4119-42A0-870B-31745E87E8B6"}],"relayed":[],"sends":[]},"id":"CCE2EB0E-26BD-4BF2-A09E-BF8BC4D0F550","edges":[],"project":{"path":"ssh:\/\/gh1.test\/home\/gh1\/proj","name":"proj @ gh1.test","lastOpenedAt":819990962.2154417}}
"""#.utf8)
let graph = try JSONDecoder().decode(LoopGraph.self, from: data)
let encoder = JSONEncoder()
encoder.outputFormatting = [.sortedKeys]
let again = try encoder.encode(graph)
print("AGAIN " + String(decoding: again, as: UTF8.self))
func object(_ d: Data) throws -> Any { try JSONSerialization.jsonObject(with: d) }
func walk(_ x: Any, _ y: Any, _ path: String) {
  if let x = x as? [String: Any], let y = y as? [String: Any] {
    for k in Set(x.keys).union(y.keys) {
      guard let p = x[k], let q = y[k] else { print(path, k, "missing"); continue }
      walk(p, q, path + "." + k)
    }
    if !((x as NSDictionary) == (y as NSDictionary)) { print("dictionary differs at", path) }
  } else if let x = x as? [Any], let y = y as? [Any] {
    for (i, p) in zip(x, y).enumerated() { walk(p.0, p.1, path + "[\(i)]") }
    if !((x as NSArray) == (y as NSArray)) { print("array differs at", path) }
  } else if !((x as? NSObject)?.isEqual(y) ?? false) { print("value differs at", path, x, type(of: x), y, type(of: y)) }
}
walk(try object(data), try object(again), "")
var bad = 0
for i in 0..<2000 {
  let value = 819990962.2154417 + Double(i) * 1.0000137
  let text = Data("{\"a\":\(value)}".utf8)
  let kept = try JSONEncoder().encode(JSONDecoder().decode([String: Double].self, from: text))
  if try (object(text) as? NSDictionary) != (object(kept) as? NSDictionary) { bad += 1; if bad < 4 { print("NUMBER", String(decoding: text, as: UTF8.self), String(decoding: kept, as: UTF8.self)) } }
}
print("numbers that change:", bad, "of 2000")
let names = ProjectNames([.init(macName: "ssh://gh1.test/home/gh1/proj", hostName: "/home/gh1/proj")])
do { _ = try HandoverBundle.renamed(data, to: .host, names); print("RENAMED fine") } catch { print("RENAMED \(error)") }
var refused = 0
for _ in 0..<300 { do { _ = try HandoverBundle.renamed(data, to: .host, names) } catch { refused += 1 } }
print("refused \(refused) of 300")
var unequal = 0
for _ in 0..<300 {
  let one = try object(data) as? NSDictionary, two = try object(JSONEncoder().encode(JSONDecoder().decode(LoopGraph.self, from: data))) as? NSDictionary
  if one != two { unequal += 1 }
}
print("unequal \(unequal) of 300")
