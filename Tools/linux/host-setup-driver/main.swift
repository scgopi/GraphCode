import Foundation
@testable import GraphcodeKit
let data = Data(#"""
{"project":{"lastOpenedAt":819991827.6844271,"path":"ssh:\/\/gh1.test\/home\/gh1\/proj","name":"proj @ gh1.test"},"nodes":[{"createdAt":819991827.9529079,"sessionRestarts":0,"backend":"claudeCode","metricHistory":[],"id":"B59E611A-7247-47DB-B5E6-088031EC2E06","state":{"running":{}},"loopType":"goalBased","title":"Busy","pilotState":"notPiloted","goal":{"summary":"STAYS-BUSY","pollIntervalSeconds":60,"metricDirection":"maximize","skipsUnchangedWorkspace":false},"pausesBeforeWritesOnly":false,"attachments":[]},{"createdAt":819991827.9664142,"sessionRestarts":0,"backend":"claudeCode","metricHistory":[],"id":"8A5CD018-ED7C-46B4-A74E-F55C34581B1E","state":{"idle":{}},"loopType":"proactive","title":"Group","pilotState":"piloted","subGraph":{"nodes":[{"createdAt":819991827.9752008,"sessionRestarts":0,"backend":"claudeCode","metricHistory":[],"id":"A99FD223-A1DB-450F-9158-E0C065DA5A8A","state":{"idle":{}},"loopType":"goalBased","title":"Inner","goal":{"skipsUnchangedWorkspace":false,"pollIntervalSeconds":60,"metricDirection":"maximize","summary":"waits for mail"},"pilotState":"notPiloted","pausesBeforeWritesOnly":false,"attachments":[]}],"id":"054930B5-76EE-4EDA-940B-8A821550E200","project":{"name":"Group","lastOpenedAt":819991827.9664137,"path":"Group-subgraph"},"edges":[],"mailroom":[{"at":819991832.3651574,"topic":"direct","wasWritten":true,"kind":"letter","id":1,"body":"@Inner: over, Mac to a loop 0001","author":"a human"},{"at":819991840.7183994,"topic":"direct","wasWritten":true,"kind":"letter","id":2,"body":"@Inner: over, Mac to a loop 0002","author":"a human"},{"at":819991843.7381647,"topic":"direct","wasWritten":true,"kind":"letter","id":3,"body":"@Inner: over, Mac to a loop 0003","author":"a human"},{"at":819991846.7584854,"topic":"direct","wasWritten":true,"kind":"letter","id":4,"body":"@Inner: over, Mac to a loop 0004","author":"a human"}]},"pausesBeforeWritesOnly":false,"attachments":[]}],"edges":[],"savedMail":{"relayed":[],"followUps":[{"resumesIfAbsent":false,"id":"76E70677-8D69-4066-9314-B1504F2653C3","nodeID":"B59E611A-7247-47DB-B5E6-088031EC2E06","text":"[graphcode] a letter that waits for the busy loop","recorded":true}],"sends":[]},"id":"AC3B5239-B439-4741-A35D-A6B2159C1DFF"}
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
