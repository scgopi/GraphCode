import re,sys
p='graphcode/Tests/NodWindowSizeTests.swift'; s=open(p).read()
i=s.index('func theBarOverALoopStaysInTheTitleRow'); a=s.rindex('@Test(',0,i)
s=s[:a]+'''@Test(.timeLimit(.minutes(10)), arguments: [(640.0, "Notes"), (640.0, "Paper"), (640.0, "Plans")], Loop.allCases)
  '''+s[i:]
def once(old,new):
    global s
    assert s.count(old)==1,(old,s.count(old)); s=s.replace(old,new)
once('''    let bench = try await open(
      Self.answer("Done."), in: folder(), size: CGSize(width: width, height: 700), host: host,''','''    TitleRowCount.start()
    (TitleRowCount.layouts, TitleRowCount.made, TitleRowCount.menus) = (0, 0, 0)
    var clock = ContinuousClock.now
    let bench = try await open(
      Self.answer("Done."), in: folder(), size: CGSize(width: width, height: 700), host: host,''')
once('''      for _ in 0..<8 {
        try await bench.settle(200)
        bench.window.layoutIfNeeded()''','''      var tries = 0
      for _ in 0..<8 {
        tries += 1
        try await bench.settle(200)
        bench.window.layoutIfNeeded()''')
once('''      try saveWindow(bench.window, "\\(row.name)-\\(Int(width))-\\(step)")
''','''      print("PROBE step \\(title) \\(row.name) \\(step): \\(ContinuousClock.now - clock), try \\(tries), layouts \\(TitleRowCount.layouts), made \\(TitleRowCount.made), menus \\(TitleRowCount.menus), windows \\(NSApp.windows.count), MB \\(TitleRowCount.megabytes), ok \\(problems.isEmpty)")
      (TitleRowCount.layouts, TitleRowCount.made, TitleRowCount.menus) = (0, 0, 0)
      clock = .now
      try saveWindow(bench.window, "\\(row.name)-\\(Int(width))-\\(step)")
''')
open(p,'w').write(s+open(sys.argv[1]).read())
