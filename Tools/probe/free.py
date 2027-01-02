p = 'graphcode/Tests/NodWindowSettlesTests.swift'
s = open(p).read()
a = '    override func updateConstraintsIfNeeded() {\n'
assert s.count(a) == 1
open(p, 'w').write(s.replace(a, '''    override func close() {
      super.close()
      contentViewController = nil
      toolbar = nil
    }

''' + a))
