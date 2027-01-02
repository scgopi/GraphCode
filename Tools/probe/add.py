import re,sys
p='graphcode/Tests/NodWindowSizeTests.swift'; s=open(p).read()
i=s.index('  private func open('); j=s.index('async throws -> Bench {',i)+len('async throws -> Bench {')
s=s[:j]+'\n    StallWatch.shared.name("\\(Test.current?.name ?? "?") \\(Int(size.width)) \\(beside) noSidebar:\\(hidesSidebar) \\(host == nil ? "nod" : "terminal") waiting:\\(waiting)")'+s[j:]
open(p,'w').write(s+open(sys.argv[1]).read())
