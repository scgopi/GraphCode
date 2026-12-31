# Same A/cap lineage, MIT (repository LICENSE).
# CaptureWorker.psm1 SHA256 B35472CFD934B542F4A8867D8698F6C0688931AACA9D7DB96854E8290979B592.
# Native ownership/PrintWindow ancestry: capture-prompts.ps1
# SHA256 13F2FB63BE761F6E8549CD1ABF936CBD24D64BCF3A15BCB20644BA66DB7E81F6.
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$script:CapPendingLaunches = [Collections.Generic.List[object]]::new()
$script:CapExcludedDescendants = [Collections.Generic.List[object]]::new()
$script:CapLastRollbackReceipt = $null
$script:CapTracePath = $null
$script:CapTraceFailures = [Collections.Generic.List[object]]::new()

Add-Type -AssemblyName UIAutomationClient, UIAutomationTypes, System.Drawing

# Only the required top-level, command, keyboard and foreground fragments, not
# the executable live gate. These stay aligned with the first Add-Type in
# Tools/windows/uia-live-gate.ps1 through focused contracts below.
$helperSource = @'
using System;
using System.Runtime.InteropServices;
using System.Text;
public static class CapUiaGateState {
  [StructLayout(LayoutKind.Sequential)]
  private struct Point { public int X, Y; }
  [StructLayout(LayoutKind.Sequential)]
  private struct KeybdInput {
    public ushort VirtualKey, ScanCode;
    public uint Flags, Time;
    public UIntPtr ExtraInfo;
  }
  [StructLayout(LayoutKind.Sequential)]
  private struct KeyInputRecord {
    public uint Type;
    public KeybdInput Key;
    public uint Pad0, Pad1;
  }
  [DllImport("user32.dll", SetLastError = true)]
  private static extern bool PostMessage(IntPtr window, uint message, UIntPtr wParam, IntPtr lParam);
  [DllImport("user32.dll", SetLastError = true)]
  private static extern bool ScreenToClient(IntPtr window, ref Point point);
  [DllImport("user32.dll", SetLastError = true)]
  private static extern bool SetCursorPos(int x, int y);
  [DllImport("user32.dll", SetLastError = true)]
  private static extern bool GetCursorPos(out Point point);
  [DllImport("user32.dll")]
  private static extern IntPtr WindowFromPoint(Point point);
  [DllImport("user32.dll", SetLastError = true, EntryPoint = "SendInput")]
  private static extern uint SendKeyInputs(uint count, KeyInputRecord[] inputs, int size);
  private delegate bool EnumWindowsProc(IntPtr window, IntPtr parameter);
  [DllImport("user32.dll")]
  private static extern bool EnumWindows(EnumWindowsProc callback, IntPtr parameter);
  [DllImport("user32.dll")]
  private static extern uint GetWindowThreadProcessId(IntPtr window, out uint processId);
  [DllImport("user32.dll")]
  private static extern IntPtr GetForegroundWindow();
  [DllImport("user32.dll", CharSet = CharSet.Unicode)]
  private static extern int GetClassName(IntPtr window, StringBuilder className, int capacity);
  public static IntPtr FindTopLevel(string className, uint processId) {
    IntPtr result = IntPtr.Zero;
    EnumWindows(delegate(IntPtr window, IntPtr parameter) {
      uint owner;
      GetWindowThreadProcessId(window, out owner);
      if (owner != processId) return true;
      var actualClass = new StringBuilder(256);
      GetClassName(window, actualClass, actualClass.Capacity);
      if (!String.Equals(actualClass.ToString(), className, StringComparison.Ordinal)) return true;
      result = window;
      return false;
    }, IntPtr.Zero);
    return result;
  }
  public static bool PostCommand(IntPtr window, uint command) {
    return PostMessage(window, 0x0111, (UIntPtr)command, IntPtr.Zero);
  }
  public static bool PostKeyboard(IntPtr window, uint key) {
    return PostMessage(window, 0x0100, (UIntPtr)key, IntPtr.Zero) &&
      PostMessage(window, 0x0101, (UIntPtr)key, IntPtr.Zero);
  }
  public static bool IsForegroundWindow(IntPtr window) {
    return window != IntPtr.Zero && GetForegroundWindow() == window;
  }
  public static bool PostPointerClickScreen(IntPtr window, int screenX, int screenY) {
    CapNative.PostPointerClickScreen(window, screenX, screenY, false);
    return true;
  }
  public static long[] MovePointerScreen(int screenX, int screenY) {
    if (!SetCursorPos(screenX, screenY)) return new long[0];
    Point actual;
    if (!GetCursorPos(out actual)) return new long[0];
    IntPtr target = WindowFromPoint(actual);
    uint processId;
    GetWindowThreadProcessId(target, out processId);
    return new long[] { actual.X, actual.Y, target.ToInt64(), processId };
  }
  public static int SendUnicodeText(string text) {
    if (String.IsNullOrEmpty(text)) return 0;
    var inputs = new KeyInputRecord[text.Length * 2];
    int offset = 0;
    foreach (char character in text) {
      inputs[offset++] = new KeyInputRecord {
        Type = 1, Key = new KeybdInput { ScanCode = character, Flags = 4 }
      };
      inputs[offset++] = new KeyInputRecord {
        Type = 1, Key = new KeybdInput { ScanCode = character, Flags = 6 }
      };
    }
    uint sent = SendKeyInputs((uint)inputs.Length, inputs, Marshal.SizeOf(typeof(KeyInputRecord)));
    if (sent != inputs.Length) return 0;
    return text.Length;
  }
  public static int SendKeyInput(ushort virtualKey, int count) {
    if (count <= 0) return 0;
    var inputs = new KeyInputRecord[count * 2];
    for (int index = 0; index < count; index++) {
      inputs[index * 2] = new KeyInputRecord {
        Type = 1, Key = new KeybdInput { VirtualKey = virtualKey }
      };
      inputs[index * 2 + 1] = new KeyInputRecord {
        Type = 1, Key = new KeybdInput { VirtualKey = virtualKey, Flags = 2 }
      };
    }
    uint sent = SendKeyInputs((uint)inputs.Length, inputs, Marshal.SizeOf(typeof(KeyInputRecord)));
    if (sent != inputs.Length) return 0;
    return count;
  }
  public static bool PostHover(IntPtr window, int x, int y) {
    return PostMessage(window, 0x0200, UIntPtr.Zero, (IntPtr)((y << 16) | (x & 0xffff)));
  }
}
'@

$nativeSource = @'
using System;
using System.ComponentModel;
using System.Drawing;
using System.Drawing.Imaging;
using System.Runtime.InteropServices;
using System.Text;

public sealed class CapProcessSnapshot {
  public int ProcessId { get; set; }
  public long CreationFileTimeUtc { get; set; }
  public long ExitFileTimeUtc { get; set; }
  public string ImagePath { get; set; }
  public bool IsExited { get; set; }
}

public sealed class CapWindowSnapshot {
  public int[] OuterBounds { get; set; }
  public int[] ClientBounds { get; set; }
  public uint Dpi { get; set; }
  public long Style { get; set; }
  public long ExStyle { get; set; }
  public bool HasMenu { get; set; }
}

public sealed class CapCaptureResult {
  public int Width { get; set; }
  public int Height { get; set; }
  public int SampledColors { get; set; }
  public int NonMagentaSamples { get; set; }
  public uint Dpi { get; set; }
}

public sealed class CapWindowNode {
  public long Handle, Parent, Owner;
  public int ProcessId;
  public string ClassName, Name;
  public bool Visible, Enabled;
  public int[] Bounds;
}

public sealed class CapWindowStructure {
  public long Handle, Parent, Owner;
  public int ProcessId;
  public string ClassName;
  public bool Visible, Enabled;
  public int[] Bounds;
}

public sealed class CapPointerReceipt {
  public long Window, Recipient, Foreground, PackedLParam, CursorWindow;
  public int ProcessId, RecipientProcessId, ScreenX, ScreenY, ClientX, ClientY, CursorX, CursorY;
  public long DpiContext;
  public bool MovePosted, DownPosted, UpPosted;
  public string Delivery = "POSTED_WINDOW_MESSAGES_NOT_PHYSICAL_POINTER";
}

public sealed class CapPointerDragReceipt {
  public CapPointerReceipt Start, End;
  public bool HeldMovePosted;
  public string Gesture = "SOURCE_CONNECTOR_DRAG_DROP";
  public string Delivery = "POSTED_WINDOW_MESSAGES_NOT_PHYSICAL_POINTER";
}

public static class CapNative {
  private const uint WAIT_OBJECT_0 = 0;
  private const uint WAIT_TIMEOUT = 0x102;
  private const uint WAIT_FAILED = 0xFFFFFFFF;

  [StructLayout(LayoutKind.Sequential)]
  private struct NativeRect { public int Left, Top, Right, Bottom; }

  [StructLayout(LayoutKind.Sequential)]
  private struct NativePoint { public int X, Y; }

  [StructLayout(LayoutKind.Sequential)]
  private struct NativeMonitorInfo {
    public int Size;
    public NativeRect Monitor;
    public NativeRect Work;
    public uint Flags;
  }

  [StructLayout(LayoutKind.Sequential)]
  private struct NativeFileTime { public uint Low, High; }

  [StructLayout(LayoutKind.Sequential)]
  private struct ProcessBasicInformation {
    public IntPtr ExitStatus, PebBaseAddress, AffinityMask, BasePriority, ProcessId, ParentProcessId;
  }

  [DllImport("ntdll.dll")]
  private static extern int NtQueryInformationProcess(IntPtr process, int info, out ProcessBasicInformation value, uint size, out uint length);
  [DllImport("ntdll.dll")]
  private static extern int NtQueryInformationProcess(IntPtr process, int info, out uint value, uint size, out uint length);
  [DllImport("shell32.dll", CharSet=CharSet.Unicode, SetLastError=true)]
  private static extern IntPtr CommandLineToArgvW(string command, out int count);
  [DllImport("kernel32.dll", SetLastError=true)]
  private static extern IntPtr LocalFree(IntPtr memory);
  [DllImport("kernel32.dll", SetLastError=true)]
  private static extern uint GetProcessId(IntPtr process);
  [DllImport("kernel32.dll", SetLastError=true)]
  private static extern bool GetProcessTimes(IntPtr process, out NativeFileTime creation, out NativeFileTime exit, out NativeFileTime kernel, out NativeFileTime user);
  [DllImport("kernel32.dll", CharSet=CharSet.Unicode, SetLastError=true)]
  private static extern bool QueryFullProcessImageNameW(IntPtr process, uint flags, IntPtr image, ref uint size);
  [DllImport("kernel32.dll", SetLastError=true)]
  private static extern uint WaitForSingleObject(IntPtr handle, uint milliseconds);
  [DllImport("kernel32.dll", SetLastError=true)]
  private static extern bool TerminateProcess(IntPtr process, uint exitCode);
  [DllImport("user32.dll", SetLastError=true)]
  private static extern uint GetWindowThreadProcessId(IntPtr window, out uint processId);
  [DllImport("user32.dll", SetLastError=true)]
  private static extern bool GetWindowRect(IntPtr window, out NativeRect rect);
  [DllImport("user32.dll", SetLastError=true)]
  private static extern bool GetClientRect(IntPtr window, out NativeRect rect);
  [DllImport("user32.dll")]
  private static extern uint GetDpiForWindow(IntPtr window);
  [DllImport("user32.dll", EntryPoint="GetWindowLongPtrW", SetLastError=true)]
  private static extern IntPtr GetWindowLongPtr(IntPtr window, int index);
  [DllImport("user32.dll")]
  private static extern IntPtr GetMenu(IntPtr window);
  [DllImport("user32.dll", SetLastError=true)]
  private static extern bool AdjustWindowRectExForDpi(ref NativeRect rect, uint style, bool hasMenu, uint exStyle, uint dpi);
  [DllImport("user32.dll", SetLastError=true)]
  private static extern bool SetWindowPos(IntPtr window, IntPtr insertAfter, int x, int y, int width, int height, uint flags);
  [DllImport("user32.dll")]
  private static extern IntPtr MonitorFromPoint(NativePoint point, uint flags);
  [DllImport("user32.dll", CharSet=CharSet.Unicode, SetLastError=true)]
  private static extern bool GetMonitorInfo(IntPtr monitor, ref NativeMonitorInfo info);
  [DllImport("user32.dll", SetLastError=true)]
  private static extern IntPtr SetThreadDpiAwarenessContext(IntPtr context);
  [DllImport("user32.dll")] private static extern IntPtr GetThreadDpiAwarenessContext();
  [DllImport("user32.dll", SetLastError=true)] private static extern bool EnumWindows(WindowCallback callback, IntPtr value);
  [DllImport("user32.dll")] private static extern bool EnumChildWindows(IntPtr parent, WindowCallback callback, IntPtr value);
  private delegate bool WindowCallback(IntPtr window, IntPtr value);
  [DllImport("user32.dll")] private static extern IntPtr GetAncestor(IntPtr window, uint flags);
  [DllImport("user32.dll")] private static extern IntPtr GetWindow(IntPtr window, uint command);
  [DllImport("user32.dll")] private static extern bool IsWindowVisible(IntPtr window);
  [DllImport("user32.dll")] private static extern bool IsWindowEnabled(IntPtr window);
  [DllImport("user32.dll", CharSet=CharSet.Unicode)] private static extern int GetClassName(IntPtr window, StringBuilder name, int size);
  [DllImport("user32.dll", CharSet=CharSet.Unicode, SetLastError=true)]
  private static extern IntPtr SendMessageTimeoutW(IntPtr window, uint message, UIntPtr count,
    StringBuilder text, uint flags, uint timeout, out UIntPtr result);
  [DllImport("user32.dll", SetLastError=true)] private static extern bool ScreenToClient(IntPtr window, ref NativePoint point);
  [DllImport("user32.dll")] private static extern IntPtr WindowFromPoint(NativePoint point);
  [DllImport("user32.dll")] private static extern IntPtr GetForegroundWindow();
  [DllImport("user32.dll", SetLastError=true)] private static extern bool GetCursorPos(out NativePoint point);
  [DllImport("user32.dll", SetLastError=true)] private static extern bool PostMessage(IntPtr window, uint message, UIntPtr wParam, IntPtr lParam);
  [DllImport("kernel32.dll", CharSet=CharSet.Unicode, SetLastError=true)]
  private static extern bool WaitNamedPipeW(string name, uint timeout);
  [DllImport("kernel32.dll", SetLastError=true)]
  private static extern bool GetNamedPipeServerProcessId(Microsoft.Win32.SafeHandles.SafePipeHandle pipe, out uint processId);

  private static IntPtr EnterPerMonitorV2() {
    IntPtr previous = SetThreadDpiAwarenessContext(new IntPtr(-4));
    if (previous == IntPtr.Zero)
      throw new InvalidOperationException("Cannot enter per-monitor-v2 DPI awareness: " + Marshal.GetLastWin32Error());
    return previous;
  }

  private static void RestoreDpiAwareness(IntPtr previous, Exception primary = null) {
    if (SetThreadDpiAwarenessContext(previous) == IntPtr.Zero) {
      var error = new InvalidOperationException("Cannot restore the capture thread DPI awareness: " + Marshal.GetLastWin32Error());
      if (primary != null) throw new AggregateException("Native operation and DPI restoration failed.", primary, error);
      throw error;
    }
  }

  public static void AssertWindowAncestry(CapWindowNode expected, CapWindowNode observed) {
    if (expected == null || observed == null)
      throw new InvalidOperationException("Window family: missing selected ancestry.");
    if (expected.Handle != observed.Handle || expected.ProcessId != observed.ProcessId ||
        expected.Parent != observed.Parent || expected.Owner != observed.Owner) {
      var error = new InvalidOperationException("Window family: selected ancestry changed.");
      error.Data["WindowAncestryFailure"] = new { Handle=observed.Handle, ProcessId=observed.ProcessId,
        Parent=observed.Parent, Owner=observed.Owner, ExpectedHandle=expected.Handle,
        ExpectedProcessId=expected.ProcessId, ExpectedParent=expected.Parent, ExpectedOwner=expected.Owner };
      throw error;
    }
  }

  public static CapWindowNode[] SelectWindowFamily(CapWindowNode[] topology, long[] topLevelHandles,
    long rootHandle, int expectedPid) {
    if (topology == null || topLevelHandles == null || rootHandle == 0 || expectedPid <= 0)
      throw new InvalidOperationException("Window family: missing root or topology.");
    var nodes = new System.Collections.Generic.Dictionary<long, CapWindowNode>();
    var order = new System.Collections.Generic.List<CapWindowNode>();
    foreach (var node in topology) {
      if (node == null || node.Handle == 0)
        throw new InvalidOperationException("Window family: invalid window.");
      CapWindowNode prior;
      if (nodes.TryGetValue(node.Handle, out prior)) {
        if (node.Handle == rootHandle || prior.Parent != node.Parent || prior.Owner != node.Owner ||
            prior.ProcessId != node.ProcessId)
          throw new InvalidOperationException("Window family: ambiguous or conflicting duplicate window.");
      } else { nodes.Add(node.Handle, node); order.Add(node); }
    }
    var tops = new System.Collections.Generic.HashSet<long>();
    foreach (long handle in topLevelHandles)
      if (!nodes.ContainsKey(handle) || !tops.Add(handle))
        throw new InvalidOperationException("Window family: missing or duplicate top-level window.");
    if (!tops.Contains(rootHandle) || nodes[rootHandle].ProcessId != expectedPid)
      throw new InvalidOperationException("Window family: missing or foreign root.");
    var included = new System.Collections.Generic.Dictionary<long, bool>();
    foreach (long handle in topLevelHandles) {
      var path = new System.Collections.Generic.List<long>();
      var seen = new System.Collections.Generic.HashSet<long>();
      long cursor = handle;
      while (cursor != 0 && !included.ContainsKey(cursor)) {
        if (!tops.Contains(cursor))
          throw new InvalidOperationException("Window family: unresolved nonzero owner.");
        if (!seen.Add(cursor))
          throw new InvalidOperationException("Window family: cyclic ownership.");
        if (nodes[cursor].ProcessId != expectedPid)
          throw new InvalidOperationException("Window family: foreign top-level process.");
        path.Add(cursor);
        cursor = nodes[cursor].Owner;
      }
      bool member = cursor != 0 && included[cursor];
      for (int index = path.Count - 1; index >= 0; index--) {
        member = path[index] == rootHandle || member;
        included.Add(path[index], member);
      }
    }
    foreach (var node in order) {
      if (!included.ContainsKey(node.Handle)) included.Add(node.Handle, false);
      if (node.Owner != 0 && !tops.Contains(node.Owner))
        throw new InvalidOperationException("Window family: unresolved nonzero owner.");
      if (!tops.Contains(node.Handle) && (node.Parent == 0 || !nodes.ContainsKey(node.Parent)))
        throw new InvalidOperationException("Window family: missing parent ancestry.");
    }
    var states = new System.Collections.Generic.Dictionary<long, int>();
    foreach (var node in order) {
      var stack = new System.Collections.Generic.Stack<(long Handle, bool Exit)>();
      stack.Push((node.Handle, false));
      while (stack.Count != 0) {
        var next = stack.Pop();
        if (next.Exit) { states[next.Handle] = 2; continue; }
        int state;
        if (states.TryGetValue(next.Handle, out state)) {
          if (state == 1) throw new InvalidOperationException("Window family: cyclic ancestry.");
          continue;
        }
        states.Add(next.Handle, 1);
        stack.Push((next.Handle, true));
        var current = nodes[next.Handle];
        if (nodes.ContainsKey(current.Parent)) stack.Push((current.Parent, false));
        if (current.Owner != 0) stack.Push((current.Owner, false));
      }
    }
    bool changed;
    do {
      changed = false;
      foreach (var node in order) {
        bool parentIncluded, ownerIncluded;
        if (!included[node.Handle] &&
            ((included.TryGetValue(node.Parent, out parentIncluded) && parentIncluded) ||
             (included.TryGetValue(node.Owner, out ownerIncluded) && ownerIncluded))) {
          included[node.Handle] = true;
          changed = true;
        }
      }
    } while (changed);
    var selected = new System.Collections.Generic.List<CapWindowNode>();
    foreach (var node in order) {
      if (!included[node.Handle]) continue;
      if (node.ProcessId != expectedPid || (node.Owner != 0 && !included[node.Owner]))
        throw new InvalidOperationException("Window family: foreign or conflicting selected window.");
      selected.Add(node);
    }
    return selected.ToArray();
  }

  private static void CheckWindowCensusDeadline(System.Diagnostics.Stopwatch clock) {
    if (clock.ElapsedMilliseconds > 2000) throw new InvalidOperationException("Owned window census exceeded 2000ms.");
  }

  private static CapWindowNode ReadTopology(IntPtr window, uint pid) {
    return new CapWindowNode { Handle=window.ToInt64(), Parent=GetAncestor(window, 1).ToInt64(),
      Owner=GetWindow(window, 4).ToInt64(), ProcessId=(int)pid };
  }

  private static CapWindowNode[] CollectWindowFamily(IntPtr rootWindow, int expectedPid,
    System.Diagnostics.Stopwatch clock) {
    if (rootWindow == IntPtr.Zero || expectedPid <= 0)
      throw new InvalidOperationException("Window family: missing root or process.");
    Exception failure = null;
    var topology = new System.Collections.Generic.List<CapWindowNode>();
    var topHandles = new System.Collections.Generic.List<long>();
    bool complete = EnumWindows(delegate(IntPtr window, IntPtr value) {
      try {
        CheckWindowCensusDeadline(clock);
        uint pid;
        GetWindowThreadProcessId(window, out pid);
        if (pid != expectedPid) return true;
        topHandles.Add(window.ToInt64());
        topology.Add(ReadTopology(window, pid));
        return true;
      } catch (Exception error) { failure=error; return false; }
    }, IntPtr.Zero);
    if (failure != null) throw failure;
    if (!complete) throw new InvalidOperationException("Owned EnumWindows failed: " + Marshal.GetLastWin32Error());
    var roots = SelectWindowFamily(topology.ToArray(), topHandles.ToArray(), rootWindow.ToInt64(), expectedPid);
    CheckWindowCensusDeadline(clock);
    foreach (var root in roots) {
      EnumChildWindows(new IntPtr(root.Handle), delegate(IntPtr window, IntPtr value) {
        try {
          CheckWindowCensusDeadline(clock);
          uint childPid;
          if (GetWindowThreadProcessId(window, out childPid) == 0 || childPid != expectedPid)
            throw new InvalidOperationException("Window family: missing or foreign descendant process.");
          topology.Add(ReadTopology(window, childPid));
          return true;
        } catch (Exception error) { failure=error; return false; }
      }, IntPtr.Zero);
      if (failure != null) throw failure;
    }
    var family = SelectWindowFamily(topology.ToArray(), topHandles.ToArray(), rootWindow.ToInt64(), expectedPid);
    CheckWindowCensusDeadline(clock);
    return family;
  }

  public static CapWindowStructure[] WindowStructure(IntPtr rootWindow, int expectedPid) {
    var rows = new System.Collections.Generic.List<CapWindowStructure>();
    IntPtr previous = EnterPerMonitorV2();
    Exception primary = null;
    try {
      var clock = System.Diagnostics.Stopwatch.StartNew();
      foreach (var node in CollectWindowFamily(rootWindow, expectedPid, clock)) {
        CheckWindowCensusDeadline(clock);
        IntPtr window = new IntPtr(node.Handle);
        uint pid;
        if (GetWindowThreadProcessId(window, out pid) == 0 || pid != expectedPid)
          throw new InvalidOperationException("Window family: selected process changed.");
        var cls = new StringBuilder(256);
        if (GetClassName(window, cls, cls.Capacity) == 0)
          throw new InvalidOperationException("Window census class query failed.");
        NativeRect bounds;
        if (!GetWindowRect(window, out bounds))
          throw new InvalidOperationException("Window census bounds query failed.");
        bool visible = IsWindowVisible(window), enabled = IsWindowEnabled(window);
        var liveTopology = ReadTopology(window, pid);
        AssertWindowAncestry(node, liveTopology);
        rows.Add(new CapWindowStructure { Handle=window.ToInt64(), Parent=liveTopology.Parent,
          Owner=liveTopology.Owner, ProcessId=(int)pid, ClassName=cls.ToString(), Visible=visible, Enabled=enabled,
          Bounds=new int[] {bounds.Left,bounds.Top,bounds.Right,bounds.Bottom} });
      }
      CheckWindowCensusDeadline(clock);
      return rows.ToArray();
    } catch (Exception error) { error.Data["ObservedRows"]=rows.ToArray(); primary=error; throw; }
    finally { RestoreDpiAwareness(previous, primary); }
  }

  public static CapWindowNode[] WindowHierarchy(IntPtr rootWindow, int expectedPid) {
    var rows = new System.Collections.Generic.List<CapWindowNode>();
    IntPtr previous = EnterPerMonitorV2();
    Exception primary = null;
    try {
      var clock = System.Diagnostics.Stopwatch.StartNew();
      var family = CollectWindowFamily(rootWindow, expectedPid, clock);
      foreach (var node in family) {
        IntPtr window = new IntPtr(node.Handle);
        CheckWindowCensusDeadline(clock);
        uint pid;
        uint thread = GetWindowThreadProcessId(window, out pid);
        if (thread == 0)
          throw new InvalidOperationException("Window census process query failed.");
        if (pid != expectedPid) throw new InvalidOperationException("Window family: selected process changed.");
        var cls = new StringBuilder(256);
        var name = new StringBuilder(512);
        if (GetClassName(window, cls, cls.Capacity) == 0)
          throw new InvalidOperationException("Window census class query failed.");
        NativeRect bounds;
        if (!GetWindowRect(window, out bounds))
          throw new InvalidOperationException("Window census bounds query failed.");
        bool visible = IsWindowVisible(window), enabled = IsWindowEnabled(window);
        var liveTopology = ReadTopology(window, pid);
        AssertWindowAncestry(node, liveTopology);
        long parent = liveTopology.Parent, owner = liveTopology.Owner;
        UIntPtr textResult;
        if (SendMessageTimeoutW(window, 0x000D, (UIntPtr)name.Capacity, name, 2, 50, out textResult) == IntPtr.Zero) {
          int nativeError = Marshal.GetLastWin32Error();
          var error = new InvalidOperationException("Window census text query failed/timed out for HWND " + window);
          error.Data["WindowTextQueryFailure"] = new { Handle=window.ToInt64(), ClassName=cls.ToString(),
            ProcessId=pid, ThreadId=thread, Win32Error=nativeError, Parent=parent, Owner=owner,
            Visible=visible, Enabled=enabled, Left=bounds.Left, Top=bounds.Top, Right=bounds.Right, Bottom=bounds.Bottom };
          throw error;
        }
        rows.Add(new CapWindowNode { Handle=window.ToInt64(), Parent=parent, Owner=owner,
          ProcessId=(int)pid, ClassName=cls.ToString(), Name=name.ToString(), Visible=visible, Enabled=enabled,
          Bounds=new int[] {bounds.Left,bounds.Top,bounds.Right,bounds.Bottom} });
      }
      CheckWindowCensusDeadline(clock);
      return rows.ToArray();
    } catch (Exception error) { error.Data["ObservedRows"]=rows.ToArray(); primary=error; throw; }
    finally { RestoreDpiAwareness(previous, primary); }
  }

  public static int[] ConvertPointerScreen(IntPtr window, int screenX, int screenY) {
    IntPtr previous=EnterPerMonitorV2();
    Exception primary=null;
    try {
      if (screenX < short.MinValue || screenX > short.MaxValue || screenY < short.MinValue || screenY > short.MaxValue)
        throw new InvalidOperationException("Pointer screen coordinates exceed signed native conversion range.");
      var point=new NativePoint { X=screenX, Y=screenY };
      if (!ScreenToClient(window, ref point))
        throw new InvalidOperationException("ScreenToClient failed: " + Marshal.GetLastWin32Error() +
          "; HWND=" + window + "; screen=" + screenX + "," + screenY + "; DPI=PMv2");
      if (point.X < short.MinValue || point.X > short.MaxValue || point.Y < short.MinValue || point.Y > short.MaxValue)
        throw new InvalidOperationException("Pointer client coordinates exceed signed LPARAM range.");
      return new int[] { point.X, point.Y };
    } catch (Exception error) { primary=error; throw; }
    finally { RestoreDpiAwareness(previous, primary); }
  }

  public static CapPointerReceipt PostPointerClickScreen(IntPtr window, int screenX, int screenY, bool requireRecipient = true) {
    IntPtr previous = EnterPerMonitorV2();
    Exception primary=null;
    try {
      var result=ObservePointer(window, screenX, screenY, requireRecipient);
      DispatchPointerMessages(result, delegate(uint message, uint keys, long position) {
        return PostMessage(window, message, (UIntPtr)keys, new IntPtr(position));
      });
      return result;
    } catch (Exception error) { primary=error; throw; }
    finally { RestoreDpiAwareness(previous, primary); }
  }

  private static CapPointerReceipt ObservePointer(IntPtr window, int screenX, int screenY, bool requireRecipient) {
      NativePoint cursor;
      if (!GetCursorPos(out cursor))
        throw new InvalidOperationException("Pointer cursor observation failed: " + Marshal.GetLastWin32Error());
      var point = new NativePoint { X=screenX, Y=screenY };
      var recipient = WindowFromPoint(point);
      uint pid=0, recipientPid=0;
      uint intendedThread = window == IntPtr.Zero ? 0 : GetWindowThreadProcessId(window, out pid);
      uint recipientThread = recipient == IntPtr.Zero ? 0 : GetWindowThreadProcessId(recipient, out recipientPid);
      if (intendedThread == 0 ||
          (requireRecipient && (recipient != window || recipientThread == 0 || recipientPid != pid)))
        throw new InvalidOperationException("Pointer recipient differs from intended owned HWND; intended=" +
          window + "; intendedPID=" + pid + "; recipient=" + recipient + "; recipientPID=" + recipientPid +
          "; screen=" + screenX + "," + screenY + "; foreground=" + GetForegroundWindow() +
          "; cursor=" + cursor.X + "," + cursor.Y + "; cursorWindow=" + WindowFromPoint(cursor) + "; DPI=PMv2.");
      var client=ConvertPointerScreen(window, screenX, screenY);
      point.X=client[0]; point.Y=client[1];
      long packed = (point.Y & 0xffff) << 16 | (point.X & 0xffff);
      return new CapPointerReceipt { Window=window.ToInt64(), Recipient=recipient.ToInt64(),
        Foreground=GetForegroundWindow().ToInt64(), ProcessId=(int)pid, RecipientProcessId=(int)recipientPid,
        ScreenX=screenX, ScreenY=screenY, ClientX=point.X, ClientY=point.Y, PackedLParam=packed,
        DpiContext=GetThreadDpiAwarenessContext().ToInt64(), CursorX=cursor.X, CursorY=cursor.Y,
        CursorWindow=WindowFromPoint(cursor).ToInt64() };
  }

  public static CapPointerDragReceipt PostPointerDragScreen(IntPtr window, int startX, int startY, int endX, int endY) {
    IntPtr previous=EnterPerMonitorV2();
    Exception primary=null;
    var result=new CapPointerDragReceipt();
    try {
      // Observe both actual recipients before posting any part of the gesture.
      result.Start=ObservePointer(window,startX,startY,true);
      result.End=ObservePointer(window,endX,endY,true);
      DispatchPointerDragMessages(result, delegate(uint message,uint keys,long position) {
        return PostMessage(window,message,(UIntPtr)keys,new IntPtr(position));
      });
      return result;
    } catch (Exception error) {
      error.Data["PointerDragReceipt"]=result;
      primary=error;
      throw;
    }
    finally { RestoreDpiAwareness(previous, primary); }
  }

  public static void DispatchPointerDragMessages(CapPointerDragReceipt result, Func<uint,uint,long,bool> poster) {
    try {
      result.Start.MovePosted=poster(0x0200,0,result.Start.PackedLParam);
      if (result.Start.MovePosted) result.Start.DownPosted=poster(0x0201,1,result.Start.PackedLParam);
      if (result.Start.DownPosted) result.HeldMovePosted=poster(0x0200,1,result.End.PackedLParam);
      if (result.HeldMovePosted) result.End.UpPosted=poster(0x0202,0,result.End.PackedLParam);
      if (!result.Start.MovePosted || !result.Start.DownPosted || !result.HeldMovePosted || !result.End.UpPosted)
        throw new InvalidOperationException("Native pointer drag dispatch failed; no retry or synthetic release.");
    } catch (Exception error) {
      error.Data["PointerDragReceipt"]=result;
      throw;
    }
  }

  public static void DispatchPointerMessages(CapPointerReceipt result, Func<uint,uint,long,bool> poster) {
      result.MovePosted = poster(0x0200, 0, result.PackedLParam);
      if (result.MovePosted) result.DownPosted = poster(0x0201, 1, result.PackedLParam);
      if (result.DownPosted) result.UpPosted = poster(0x0202, 0, result.PackedLParam);
      if (!result.MovePosted || !result.DownPosted || !result.UpPosted)
        throw new InvalidOperationException("Native pointer dispatch failed: " +
          Marshal.GetLastWin32Error() + "; HWND=" + result.Window + "; screen=" + result.ScreenX + "," + result.ScreenY +
          "; client=" + result.ClientX + "," + result.ClientY + "; LPARAM=" + result.PackedLParam + "; move/down/up=" +
          result.MovePosted + "/" + result.DownPosted + "/" + result.UpPosted +
          "; recipient=" + result.Recipient + "; foreground=" + result.Foreground + "; DPI=" + result.DpiContext +
          "; cursor=" + result.CursorX + "," + result.CursorY + "; cursorWindow=" + result.CursorWindow);
  }

  private static long FileTime(NativeFileTime value) {
    return ((long)value.High << 32) | value.Low;
  }

  public static int ParentProcessId(IntPtr handle, int expectedPid) {
    if (handle == IntPtr.Zero || GetProcessId(handle) != (uint)expectedPid)
      throw new InvalidOperationException("Process handle/PID mismatch.");
    ProcessBasicInformation value;
    uint length;
    int status = NtQueryInformationProcess(handle, 0, out value,
      (uint)Marshal.SizeOf<ProcessBasicInformation>(), out length);
    if (status != 0 || length != Marshal.SizeOf<ProcessBasicInformation>() ||
        value.ProcessId.ToInt64() != expectedPid)
      throw new InvalidOperationException("Native parent query failed for held PID " + expectedPid + ": " + status);
    return checked((int)value.ParentProcessId.ToInt64());
  }

  public static int SessionId(IntPtr handle, int expectedPid) {
    if (handle == IntPtr.Zero || GetProcessId(handle) != (uint)expectedPid)
      throw new InvalidOperationException("Process handle/PID mismatch.");
    uint value, length;
    int status = NtQueryInformationProcess(handle, 24, out value, sizeof(uint), out length);
    if (status != 0 || length != sizeof(uint))
      throw new InvalidOperationException("Native session query failed for held PID " + expectedPid + ": " + status);
    return checked((int)value);
  }

  public static string[] CommandArguments(string command) {
    if (String.IsNullOrWhiteSpace(command)) throw new ArgumentException("Empty process command line.");
    int count;
    IntPtr memory = CommandLineToArgvW(command, out count);
    if (memory == IntPtr.Zero) throw new System.ComponentModel.Win32Exception();
    try {
      var result = new string[count];
      for (int i = 0; i < count; i++)
        result[i] = Marshal.PtrToStringUni(Marshal.ReadIntPtr(memory, i * IntPtr.Size));
      return result;
    } finally {
      if (LocalFree(memory) != IntPtr.Zero) throw new System.ComponentModel.Win32Exception();
    }
  }

  public static CapProcessSnapshot KernelSnapshot(IntPtr handle, int expectedPid) {
    if (handle == IntPtr.Zero) throw new ArgumentNullException("handle");
    uint pid = GetProcessId(handle);
    if (pid == 0 || pid != (uint)expectedPid) throw new InvalidOperationException("Process handle/PID mismatch.");
    NativeFileTime creation, exit, kernel, user;
    if (!GetProcessTimes(handle, out creation, out exit, out kernel, out user))
      throw new InvalidOperationException("GetProcessTimes failed: " + Marshal.GetLastWin32Error());
    uint wait = WaitForSingleObject(handle, 0);
    if (wait == WAIT_FAILED) throw new InvalidOperationException("WaitForSingleObject failed: " + Marshal.GetLastWin32Error());
    bool exited = wait == WAIT_OBJECT_0;
    return new CapProcessSnapshot {
      ProcessId = (int)pid,
      CreationFileTimeUtc = FileTime(creation),
      ExitFileTimeUtc = exited ? FileTime(exit) : 0,
      ImagePath = "",
      IsExited = exited
    };
  }

  public static string DecodeImagePath(bool success, int nativeError, IntPtr buffer, int capacity, uint length) {
    if (!success) throw new Win32Exception(nativeError);
    if (buffer == IntPtr.Zero || capacity <= 0 || length == 0 || length >= (uint)capacity)
      throw new InvalidOperationException("Native image query returned invalid buffer or length.");
    if (Marshal.ReadInt16(buffer, checked((int)length * 2)) != 0)
      throw new InvalidOperationException("Native image query returned an unterminated path.");
    string image = Marshal.PtrToStringUni(buffer, (int)length);
    if (image == null || image.Length != (int)length || image.IndexOf('\0') >= 0)
      throw new InvalidOperationException("Native image query returned inconsistent path content.");
    return image;
  }

  public static string ImagePath(IntPtr handle, int expectedPid) {
    if (handle == IntPtr.Zero || GetProcessId(handle) != (uint)expectedPid)
      throw new InvalidOperationException("Process handle/PID mismatch.");
    const int capacity = 32768;
    IntPtr buffer = Marshal.AllocHGlobal(capacity * 2);
    try {
      var initialized = new short[capacity];
      Array.Fill(initialized, (short)-1);
      Marshal.Copy(initialized, 0, buffer, capacity);
      uint size = capacity;
      bool success = QueryFullProcessImageNameW(handle, 0, buffer, ref size);
      int nativeError = Marshal.GetLastWin32Error();
      return DecodeImagePath(success, nativeError, buffer, capacity, size);
    } finally { Marshal.FreeHGlobal(buffer); }
  }

  public static CapProcessSnapshot Snapshot(IntPtr handle, int expectedPid) {
    var snapshot = KernelSnapshot(handle, expectedPid);
    try {
      snapshot.ImagePath = ImagePath(handle, expectedPid);
    } catch (Win32Exception error) {
      if (!snapshot.IsExited)
        throw new InvalidOperationException("QueryFullProcessImageName failed for live PID " +
          expectedPid + ": " + error.NativeErrorCode, error);
    }
    return snapshot;
  }

  public static int WindowProcessId(IntPtr window) {
    uint processId;
    if (window == IntPtr.Zero || GetWindowThreadProcessId(window, out processId) == 0 || processId == 0)
      throw new InvalidOperationException("GetWindowThreadProcessId failed: " + Marshal.GetLastWin32Error());
    return (int)processId;
  }

  public static bool IsExited(IntPtr handle, int pid) {
    uint wait = WaitForSingleObject(handle, 0);
    if (wait == WAIT_OBJECT_0) return true;
    if (wait == WAIT_TIMEOUT) return false;
    throw new InvalidOperationException("Kernel wait failed for PID " + pid + ": " + Marshal.GetLastWin32Error());
  }

  public static bool WaitForExit(IntPtr handle, int pid, long creationFileTimeUtc, long deadlineTimestamp, out int waitMilliseconds) {
    long configuredTimestamp;
    return WaitForExit(handle, pid, creationFileTimeUtc, deadlineTimestamp, out waitMilliseconds, out configuredTimestamp);
  }

  public static bool WaitForExit(IntPtr handle, int pid, long creationFileTimeUtc, long deadlineTimestamp, out int waitMilliseconds, out long configuredTimestamp) {
    waitMilliseconds = 0;
    configuredTimestamp = 0;
    if (handle == IntPtr.Zero || GetProcessId(handle) != (uint)pid)
      throw new InvalidOperationException("Process handle/PID mismatch.");
    NativeFileTime creation, exit, kernel, user;
    if (!GetProcessTimes(handle, out creation, out exit, out kernel, out user))
      throw new InvalidOperationException("GetProcessTimes failed: " + Marshal.GetLastWin32Error());
    if (FileTime(creation) != creationFileTimeUtc)
      throw new InvalidOperationException("Process handle/generation mismatch.");
    configuredTimestamp = System.Diagnostics.Stopwatch.GetTimestamp();
    waitMilliseconds = (int)Math.Max(0, Math.Floor(
      (deadlineTimestamp - configuredTimestamp) * 1000.0 / System.Diagnostics.Stopwatch.Frequency));
    uint wait = WaitForSingleObject(handle, (uint)waitMilliseconds);
    if (wait == WAIT_OBJECT_0) return true;
    if (wait == WAIT_TIMEOUT) return false;
    throw new InvalidOperationException("Kernel wait failed for PID " + pid + ": " + Marshal.GetLastWin32Error());
  }

  public static bool Terminate(IntPtr handle, int pid, uint exitCode, int timeoutMilliseconds) {
    if (IsExited(handle, pid)) return false;
    bool terminated = TerminateProcess(handle, exitCode);
    int terminateError = terminated ? 0 : Marshal.GetLastWin32Error();
    uint wait = WaitForSingleObject(handle, (uint)timeoutMilliseconds);
    if (wait == WAIT_OBJECT_0) return terminated;
    throw new InvalidOperationException("Guarded process did not exit within " + timeoutMilliseconds +
      " ms; TerminateProcess=" + terminated + " error=" + terminateError + " wait=" + wait);
  }

  public static bool SetWindowPosition(IntPtr window, int x, int y, int width, int height) {
    IntPtr previous = EnterPerMonitorV2();
    try {
      return SetWindowPos(window, IntPtr.Zero, x, y, width, height, 0x0014);
    } finally {
      RestoreDpiAwareness(previous);
    }
  }

  public static int[] AdjustWindowRectForDpi(int clientWidth, int clientHeight, long style, bool hasMenu, long exStyle, uint dpi) {
    if (clientWidth <= 0 || clientHeight <= 0 || dpi == 0)
      throw new ArgumentOutOfRangeException("DPI window geometry requires positive dimensions and DPI.");
    var rect = new NativeRect { Left = 0, Top = 0, Right = clientWidth, Bottom = clientHeight };
    if (!AdjustWindowRectExForDpi(ref rect, unchecked((uint)style), hasMenu, unchecked((uint)exStyle), dpi))
      throw new InvalidOperationException("AdjustWindowRectExForDpi failed: " + Marshal.GetLastWin32Error());
    return new[] { rect.Left, rect.Top, rect.Right, rect.Bottom, rect.Right - rect.Left, rect.Bottom - rect.Top };
  }

  public static int[] PrimaryPhysicalWorkArea() {
    IntPtr previous = EnterPerMonitorV2();
    try {
      IntPtr monitor = MonitorFromPoint(new NativePoint { X = 0, Y = 0 }, 1);
      if (monitor == IntPtr.Zero)
        throw new InvalidOperationException("Cannot select the primary monitor: " + Marshal.GetLastWin32Error());
      var info = new NativeMonitorInfo { Size = Marshal.SizeOf<NativeMonitorInfo>() };
      if (!GetMonitorInfo(monitor, ref info))
        throw new InvalidOperationException("Cannot query the primary monitor work area: " + Marshal.GetLastWin32Error());
      if (info.Work.Right <= info.Work.Left || info.Work.Bottom <= info.Work.Top)
        throw new InvalidOperationException("Primary monitor physical work area is empty.");
      return new[] { info.Work.Left, info.Work.Top, info.Work.Right, info.Work.Bottom };
    } finally {
      RestoreDpiAwareness(previous);
    }
  }

  public static CapWindowSnapshot WindowSnapshot(IntPtr window, int expectedPid) {
    uint owner;
    if (window == IntPtr.Zero || GetWindowThreadProcessId(window, out owner) == 0 || owner != (uint)expectedPid)
      throw new InvalidOperationException("Window ownership mismatch.");
    IntPtr previous = EnterPerMonitorV2();
    try {
      NativeRect outer, client;
      if (!GetWindowRect(window, out outer) || !GetClientRect(window, out client))
        throw new InvalidOperationException("Window geometry query failed: " + Marshal.GetLastWin32Error());
      return new CapWindowSnapshot {
        OuterBounds = new[] { outer.Left, outer.Top, outer.Right, outer.Bottom },
        ClientBounds = new[] { client.Left, client.Top, client.Right, client.Bottom },
        Dpi = GetDpiForWindow(window),
        Style = GetWindowLongPtr(window, -16).ToInt64(),
        ExStyle = GetWindowLongPtr(window, -20).ToInt64(),
        HasMenu = GetMenu(window) != IntPtr.Zero
      };
    } finally {
      RestoreDpiAwareness(previous);
    }
  }

  public static CapCaptureResult CaptureWindow(IntPtr window, int expectedPid, string path) {
    uint owner;
    if (window == IntPtr.Zero || GetWindowThreadProcessId(window, out owner) == 0 || owner != (uint)expectedPid)
      throw new InvalidOperationException("Capture ownership mismatch.");
    IntPtr previous = EnterPerMonitorV2();
    try {
      NativeRect rect;
      if (!GetWindowRect(window, out rect) || rect.Right <= rect.Left || rect.Bottom <= rect.Top)
        throw new InvalidOperationException("Capture geometry mismatch.");
      int width = rect.Right - rect.Left, height = rect.Bottom - rect.Top;
      using (var bitmap = new Bitmap(width, height, PixelFormat.Format24bppRgb))
      using (var graphics = Graphics.FromImage(bitmap)) {
        graphics.Clear(Color.Magenta);
        IntPtr dc = graphics.GetHdc();
        bool ok;
        try { ok = PrintWindow(window, dc, 2); }
        finally { graphics.ReleaseHdc(dc); }
        if (!ok) throw new InvalidOperationException("PrintWindow(flag=2) failed.");
        var colors = new System.Collections.Generic.HashSet<int>();
        int nonMagenta = 0;
        for (int y = 4; y < bitmap.Height; y += 12) {
          for (int x = 4; x < bitmap.Width; x += 12) {
            int color = bitmap.GetPixel(x, y).ToArgb();
            colors.Add(color);
            if (color != Color.Magenta.ToArgb()) nonMagenta++;
          }
        }
        if (colors.Count < 4 || nonMagenta < 20)
          throw new InvalidOperationException("PrintWindow pixel check failed: distinct=" + colors.Count + " painted=" + nonMagenta);
        bitmap.Save(path, ImageFormat.Png);
        return new CapCaptureResult {
          Width = width,
          Height = height,
          SampledColors = colors.Count,
          NonMagentaSamples = nonMagenta,
          Dpi = GetDpiForWindow(window)
        };
      }
    } finally {
      RestoreDpiAwareness(previous);
    }
  }

  public static int ProbePipe(string pipeName, uint timeoutMilliseconds) {
    if (String.IsNullOrWhiteSpace(pipeName) || pipeName.Contains("\\") || pipeName.Contains("/"))
      throw new ArgumentException("PipeName must be an unqualified unique pipe name.", "pipeName");
    string path = @"\\.\pipe\" + pipeName;
    if (WaitNamedPipeW(path, timeoutMilliseconds)) return 0;
    return Marshal.GetLastWin32Error();
  }

  // This connection's kernel peer is not evidence of another client's connection or process custody.
  public static int PipeServerProcessId(Microsoft.Win32.SafeHandles.SafePipeHandle pipe) {
    if (pipe == null) throw new ArgumentNullException("pipe");
    if (pipe.IsClosed) throw new ObjectDisposedException("pipe");
    if (pipe.IsInvalid) throw new ArgumentException("A valid connected pipe handle is required.", "pipe");
    uint processId;
    if (!GetNamedPipeServerProcessId(pipe, out processId))
      throw new Win32Exception(Marshal.GetLastWin32Error());
    if (processId == 0) throw new InvalidOperationException("The pipe server PID is unavailable.");
    return checked((int)processId);
  }

  [DllImport("user32.dll", SetLastError=true)]
  private static extern bool PrintWindow(IntPtr window, IntPtr dc, uint flags);
}
'@

if (-not ('CapNative' -as [type])) {
    Add-Type -TypeDefinition ($nativeSource + [regex]::Replace($helperSource,'(?m)^using .*;\r?$','')) -ReferencedAssemblies @(
        [System.Drawing.Bitmap].Assembly.Location,
        [System.Drawing.Graphics].Assembly.Location,
        [System.Drawing.Color].Assembly.Location,
        [Microsoft.Win32.SafeHandles.SafePipeHandle].Assembly.Location,
        (Join-Path $PSHOME 'System.Private.Windows.Core.dll'),
        (Join-Path $PSHOME 'System.Private.Windows.GdiPlus.dll'),
        'System.Collections.dll',
        'System.ComponentModel.Primitives.dll',
        'Microsoft.Win32.Primitives.dll'
    )
}

function Set-CapTracePath {
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$Path)
    $script:CapTracePath = [IO.Path]::GetFullPath($Path)
}

$jobSource = @'
using System;
using System.ComponentModel;
using System.Diagnostics;
using System.Runtime.InteropServices;
// Adapted from this repository's Packaging.Standalone.Tests.ps1 StandaloneProcessJob.
public static class CapProcessJob {
  [StructLayout(LayoutKind.Sequential)]
  struct BasicLimits { public long ProcessTime, JobTime; public uint Flags; public UIntPtr Min, Max; public uint Active; public UIntPtr Affinity; public uint Priority, Scheduling; }
  [StructLayout(LayoutKind.Sequential)]
  struct IoCounters { public ulong ReadOps, WriteOps, OtherOps, ReadBytes, WriteBytes, OtherBytes; }
  [StructLayout(LayoutKind.Sequential)]
  struct Limits { public BasicLimits Basic; public IoCounters Io; public UIntPtr ProcessMemory, JobMemory, PeakProcessMemory, PeakJobMemory; }
  [StructLayout(LayoutKind.Sequential)]
  struct Accounting { public long User, Kernel, PeriodUser, PeriodKernel; public uint Faults, Total, Active, Terminated; }
  [DllImport("kernel32.dll", SetLastError=true)] static extern IntPtr CreateJobObjectW(IntPtr attributes, IntPtr name);
  [DllImport("kernel32.dll", SetLastError=true)] static extern bool SetInformationJobObject(IntPtr job, int info, ref Limits limits, uint size);
  [DllImport("kernel32.dll", SetLastError=true)] static extern bool QueryInformationJobObject(IntPtr job, int info, out Accounting value, uint size, IntPtr length);
  [DllImport("kernel32.dll", SetLastError=true)] static extern bool QueryInformationJobObject(IntPtr job, int info, IntPtr buffer, uint size, IntPtr length);
  [DllImport("kernel32.dll", SetLastError=true)] static extern bool IsProcessInJob(IntPtr process, IntPtr job, out bool result);
  [DllImport("kernel32.dll", SetLastError=true)] static extern bool AssignProcessToJobObject(IntPtr job, IntPtr process);
  [DllImport("kernel32.dll", SetLastError=true)] static extern bool TerminateJobObject(IntPtr job, uint code);
  [DllImport("kernel32.dll", SetLastError=true)] static extern bool CloseHandle(IntPtr handle);
  [DllImport("kernel32.dll", SetLastError=true)] static extern IntPtr GetStdHandle(int number);
  [DllImport("kernel32.dll", SetLastError=true)] static extern bool SetHandleInformation(IntPtr handle, uint mask, uint flags);
  public static void ClearStandardHandleInheritance() {
    foreach (int number in new[] { -10, -11, -12 }) {
      IntPtr handle = GetStdHandle(number);
      if (handle == IntPtr.Zero || handle == new IntPtr(-1))
        throw new InvalidOperationException("Invalid own STD handle: " + number);
      if (!SetHandleInformation(handle, 1, 0)) throw new Win32Exception();
    }
  }
  public static IntPtr Create() {
    IntPtr job = CreateJobObjectW(IntPtr.Zero, IntPtr.Zero);
    if (job == IntPtr.Zero) throw new Win32Exception();
    var limits = new Limits();
    limits.Basic.Flags = 0x2000; // KILL_ON_JOB_CLOSE; no escape flags.
    if (!SetInformationJobObject(job, 9, ref limits, (uint)Marshal.SizeOf<Limits>())) {
      var error = new Win32Exception();
      if (!CloseHandle(job)) throw new InvalidOperationException("Job configuration and handle close both failed.", error);
      throw error;
    }
    return job;
  }
  public static bool Contains(IntPtr job, IntPtr process) {
    bool result;
    if (!IsProcessInJob(process, job, out result)) throw new Win32Exception();
    return result;
  }
  public static void Assign(IntPtr job, IntPtr process) {
    if (!AssignProcessToJobObject(job, process)) throw new Win32Exception();
    if (!Contains(job, process)) throw new InvalidOperationException("Assigned launcher is not a job member.");
  }
  public static uint Active(IntPtr job) {
    Accounting value;
    if (!QueryInformationJobObject(job, 1, out value, (uint)Marshal.SizeOf<Accounting>(), IntPtr.Zero)) throw new Win32Exception();
    return value.Active;
  }
  public static int[] Members(IntPtr job) {
    const int capacity = 4096;
    int size = 8 + capacity * IntPtr.Size;
    IntPtr buffer = Marshal.AllocHGlobal(size);
    try {
      if (!QueryInformationJobObject(job, 3, buffer, (uint)size, IntPtr.Zero)) throw new Win32Exception();
      int assigned = Marshal.ReadInt32(buffer, 0), count = Marshal.ReadInt32(buffer, 4);
      if (count < 0 || count > capacity || assigned != count)
        throw new InvalidOperationException("Incomplete job member census.");
      var result = new int[count];
      for (int i = 0; i < count; i++)
        result[i] = checked((int)Marshal.ReadIntPtr(buffer, 8 + i * IntPtr.Size).ToInt64());
      return result;
    } finally { Marshal.FreeHGlobal(buffer); }
  }
  public static void Terminate(IntPtr job) {
    if (!TerminateJobObject(job, 125)) throw new Win32Exception();
  }
  public static void WaitForEmpty(IntPtr job, int milliseconds) {
    var clock = Stopwatch.StartNew();
    while (Active(job) != 0) {
      if (clock.ElapsedMilliseconds >= milliseconds) throw new TimeoutException("Owned capture job still has active processes.");
      System.Threading.Thread.Sleep(10);
    }
  }
  public static void Close(IntPtr job) {
    if (!CloseHandle(job)) throw new Win32Exception();
  }
}
'@
if (-not ('CapProcessJob' -as [type])) {
    Add-Type -TypeDefinition $jobSource -ReferencedAssemblies @(
        'System.Runtime.dll','System.Runtime.InteropServices.dll','System.ComponentModel.Primitives.dll',
        'Microsoft.Win32.Primitives.dll','System.Diagnostics.Process.dll','System.Threading.Thread.dll'
    )
}

# Embedded in the bound module: the child cannot spawn a target until its private
# stdin gate is released after assignment and immutable launcher registration.
$jobLauncherSource = @'
$ErrorActionPreference = 'Stop'
$specBytes = [IO.File]::ReadAllBytes($specPath)
if ([Convert]::ToHexString([Security.Cryptography.SHA256]::HashData($specBytes)) -cne $specHash) {
    throw 'Contained launcher specification bytes changed.'
}
$spec = [Text.UTF8Encoding]::new($false, $true).GetString($specBytes) | ConvertFrom-Json -DateKind String
if ((Get-FileHash -LiteralPath $spec.modulePath -Algorithm SHA256).Hash -cne $spec.moduleSha256) {
    throw 'Contained launcher source binding changed.'
}
Import-Module $spec.modulePath -Force -WarningAction SilentlyContinue
[CapProcessJob]::ClearStandardHandleInheritance()
$gate = [Console]::In.ReadLineAsync()
if (-not $gate.Wait(30000) -or $gate.Result -cne $specHash) { throw 'Contained launcher gate was not authorized.' }
foreach ($path in @($spec.stdoutPath, $spec.stderrPath, $spec.targetReceiptPath, $spec.exitReceiptPath)) {
    $null = Assert-CapArtifactPath -Root $spec.root -Path $path
}
$stdout = [IO.FileStream]::new($spec.stdoutPath, [IO.FileMode]::Open, [IO.FileAccess]::Write, [IO.FileShare]::Read, 1, $true)
$stderr = $null
$process = $null
try {
    $stderr = [IO.FileStream]::new($spec.stderrPath, [IO.FileMode]::Open, [IO.FileAccess]::Write, [IO.FileShare]::Read, 1, $true)
    $info = [Diagnostics.ProcessStartInfo]::new()
    $info.FileName = $spec.filePath
    $info.WorkingDirectory = $spec.workingDirectory
    $info.UseShellExecute = $false
    $info.CreateNoWindow = $true
    $info.RedirectStandardOutput = $true
    $info.RedirectStandardError = $true
    $info.RedirectStandardInput = $true
    foreach ($argument in $spec.arguments) { $info.ArgumentList.Add([string]$argument) }
    foreach ($key in @($info.Environment.Keys)) {
        if ($key -like 'GRAPHCODE_*' -or $key -like 'ZMX_*') { $null = $info.Environment.Remove($key) }
    }
    foreach ($property in $spec.environment.PSObject.Properties) { $info.Environment[$property.Name] = [string]$property.Value }
    $process = [Diagnostics.Process]::Start($info)
    if ($null -eq $process) { throw 'Contained normal Process.Start returned null.' }
    $snapshot = Read-CapProcessSnapshot -Process $process -Role 'contained-target' `
        -CallSite 'JobLauncher.InitialSnapshot'
    if (-not $snapshot.IsExited -and $snapshot.ImagePath -ine $spec.filePath) { throw 'Contained target image differs.' }
    $outPump = $process.StandardOutput.BaseStream.CopyToAsync($stdout)
    $errPump = $process.StandardError.BaseStream.CopyToAsync($stderr)
    $process.StandardInput.Close()
    $null = Write-CapImmutableJson -Root $spec.root -Path $spec.targetReceiptPath -Value ([pscustomobject]@{
        jobId = $spec.jobId; specSha256 = $specHash; pid = [long]$snapshot.ProcessId
        creationFileTimeUtc = [long]$snapshot.CreationFileTimeUtc
        expectedImagePath = $spec.filePath; arguments = @($spec.arguments)
        attestation = 'NORMAL_START_RETAINED_HANDLE_NOT_PREEXECUTION_IDENTITY'
    })
    while (-not $process.WaitForExit(100)) {}
    $exit = Read-CapProcessSnapshot -Process $process -Role 'contained-target' `
        -CallSite 'JobLauncher.ExitSnapshot' -ExpectedPid $snapshot.ProcessId
    if (-not $exit.IsExited) { throw 'Contained target exit lacks a signalled original handle.' }
    $null = Write-CapImmutableJson -Root $spec.root -Path $spec.exitReceiptPath -Value ([pscustomobject]@{
        jobId = $spec.jobId; specSha256 = $specHash; pid = [long]$exit.ProcessId
        creationFileTimeUtc = [long]$snapshot.CreationFileTimeUtc; exitCode = [long]$process.ExitCode; kernelExited = $true
    })
    # The job owner may terminate this host while daemon descendants still hold
    # these private target pipes. Files are not labelled pipe EOF in that case.
    [Threading.Tasks.Task]::WaitAll([Threading.Tasks.Task[]]@($outPump, $errPump))
    $stdout.Flush($true); $stderr.Flush($true)
} finally {
    if ($null -ne $process) { $process.Dispose() }
    if ($null -ne $stderr) { $stderr.Dispose() }
    $stdout.Dispose()
}
'@

function Start-CapJobLauncher {
    [CmdletBinding()]
    param([string]$Root, [string]$OutputDirectory, [string]$FilePath,
        [AllowEmptyCollection()][AllowEmptyString()][string[]]$ArgumentList, [string]$WorkingDirectory,
        [string]$Role, [hashtable]$Environment = @{})
    $directory = Assert-CapArtifactPath -Root $Root -Path $OutputDirectory
    $filePath = [IO.Path]::GetFullPath($FilePath)
    if (-not [IO.Path]::IsPathFullyQualified($FilePath) -or -not [IO.File]::Exists($filePath)) {
        throw 'Contained target requires an existing absolute executable path.'
    }
    $jobId = [guid]::NewGuid().ToString('N')
    $specPath = Join-Path $directory "$jobId-launch.json"
    $stdoutPath = Join-Path $directory "$jobId-stdout.log"
    $stderrPath = Join-Path $directory "$jobId-stderr.log"
    $spec = [pscustomobject]@{
        root = $Root; jobId = $jobId; modulePath = (Join-Path $PSScriptRoot 'UiCaptureDriver.psm1')
        moduleSha256 = (Get-FileHash -LiteralPath (Join-Path $PSScriptRoot 'UiCaptureDriver.psm1') -Algorithm SHA256).Hash
        filePath = $filePath; arguments = @($ArgumentList); workingDirectory = [IO.Path]::GetFullPath($WorkingDirectory)
        environment = [pscustomobject]$Environment; stdoutPath = $stdoutPath; stderrPath = $stderrPath
        targetReceiptPath = (Join-Path $directory "$jobId-target.json")
        exitReceiptPath = (Join-Path $directory "$jobId-exit.json")
    }
    $pins = [Collections.Generic.List[IO.Stream]]::new()
    $job = [IntPtr]::Zero
    $run = $null
    try {
        foreach ($path in @($stdoutPath, $stderrPath)) {
            $created = [IO.File]::Open($path, [IO.FileMode]::CreateNew, [IO.FileAccess]::Write, [IO.FileShare]::None)
            $created.Dispose()
            $pins.Add([IO.File]::Open($path, [IO.FileMode]::Open, [IO.FileAccess]::Read, [IO.FileShare]::ReadWrite))
        }
        $specReference = Write-CapImmutableJson -Root $Root -Path $specPath -Value $spec
        $job = [CapProcessJob]::Create()
        $prefix = '$specPath = ' + "'" + $specPath.Replace("'", "''") + "'`n" +
            '$specHash = ' + "'" + $specReference.sha256 + "'`n"
        $encoded = [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($prefix + $jobLauncherSource))
        $run = Start-CapManagedProcess -FilePath (Join-Path $PSHOME 'pwsh.exe') `
            -ArgumentList @('-NoProfile','-NonInteractive','-EncodedCommand',$encoded) `
            -WorkingDirectory $WorkingDirectory -Role $Role -HoldStdin
        [CapProcessJob]::Assign($job, $run.Identity.Process.Handle)
        $run.Identity | Add-Member -NotePropertyName JobId -NotePropertyValue $jobId
        $run | Add-Member -NotePropertyMembers @{
            Job = $job; JobId = $jobId; Root = $Root; SpecSha256 = $specReference.sha256
            TargetReceiptPath = $spec.targetReceiptPath; ExitReceiptPath = $spec.exitReceiptPath
            TargetReceipt = $null; TargetExit = $null; OutputPaths = @($stdoutPath,$stderrPath)
            OutputPins = $pins; ClosedOutputPins = [Collections.Generic.List[IO.Stream]]::new()
            Members = [Collections.Generic.List[object]]::new(); GateReleased = $false
            CleanupComplete = $false; OutputProof = $null
        }
        return $run
    } catch {
        $primary = $_
        $cleanup = [Collections.Generic.List[string]]::new()
        if ($job -ne [IntPtr]::Zero) {
            try {
                [CapProcessJob]::Terminate($job)
                [CapProcessJob]::WaitForEmpty($job, 5000)
                if ([CapProcessJob]::Active($job) -ne 0) { throw 'Job not empty before close.' }
                [CapProcessJob]::Close($job)
            } catch { $cleanup.Add($_.Exception.ToString()) }
        }
        if ($run) {
            try {
                $null = Stop-CapManagedProcess -Identity $run.Identity
                if (-not $run.StdoutTask.Wait(2000) -or -not $run.StderrTask.Wait(2000)) { throw 'Unreleased launcher raw EOF unproved.' }
                $run.Identity.Process.Dispose()
            } catch { $cleanup.Add($_.Exception.ToString()) }
        }
        foreach ($pin in $pins) { $pin.Dispose() }
        if ($cleanup.Count) { throw "Contained launch failed: $($primary.Exception.Message); CLEANUP_UNPROVEN: $($cleanup -join '; ')" }
        throw $primary
    }
}

function Release-CapJobLauncher {
    [CmdletBinding()]
    param([Parameter(Mandatory)]$Run, [Parameter(Mandatory)][AllowNull()]$JournalState)
    if ($Run.GateReleased -or $Run.CleanupComplete -or
        -not [CapProcessJob]::Contains($Run.Job, $Run.Identity.Process.Handle)) { throw 'Invalid contained launcher gate state.' }
    if ($null -eq $JournalState -or
        $null -eq $JournalState.PSObject.Properties['Sequence'] -or
        $null -eq $JournalState.PSObject.Properties['Root'] -or
        $null -eq $JournalState.PSObject.Properties['Directory'] -or
        $null -eq $JournalState.PSObject.Properties['Binding'] -or
        $null -eq $JournalState.PSObject.Properties['DeadlineUtc'] -or
        [string]::IsNullOrWhiteSpace([string]$JournalState.Root) -or
        [string]::IsNullOrWhiteSpace([string]$JournalState.Directory) -or
        -not [IO.Path]::IsPathFullyQualified([string]$JournalState.Root) -or
        -not [IO.Path]::IsPathFullyQualified([string]$JournalState.Directory)) {
        throw 'Launcher requires a valid numbered journal state before gate release.'
    }
    if ($JournalState.Sequence -lt 1) { throw 'Launcher requires an immutable journal publication before gate release.' }
    $snapshot = Read-CapJournalObject $JournalState $JournalState.Sequence (New-CapJournalTransaction $JournalState)
    $entries = @($snapshot.Payload.data.entries | Where-Object {
        $_.pid -eq $Run.Identity.Pid -and $_.creationFileTimeUtc -eq $Run.Identity.CreationFileTimeUtc -and
        $_.PSObject.Properties['jobId'] -and $_.jobId -ceq $Run.JobId
    })
    if ($entries.Count -ne 1) { throw 'Publication does not bind the assigned launcher generation/job.' }
    $Run.Identity.Process.StandardInput.WriteLine($Run.SpecSha256)
    $Run.Identity.Process.StandardInput.Flush()
    $Run.Identity.Process.StandardInput.Close()
    $Run.GateReleased = $true
    $Run.TargetReceipt = Read-CapJobTargetRecord -Run $Run -Path $Run.TargetReceiptPath `
        -DeadlineUtc ([DateTime]::UtcNow.AddSeconds(10))
    return $Run.TargetReceipt
}

function Read-CapJobTargetRecord {
    param($Run, [string]$Path, [DateTime]$DeadlineUtc)
    $observation = 'NotPublished'
    $nativeError = $null
    $attempt = 0
    while ([DateTime]::UtcNow -lt $DeadlineUtc) {
        $attempt++
        $bytes = $null
        try {
            $stream = [IO.File]::Open($Path, [IO.FileMode]::Open, [IO.FileAccess]::Read,
                ([IO.FileShare]::ReadWrite -bor [IO.FileShare]::Delete))
            try {
                $memory = [IO.MemoryStream]::new()
                try { $stream.CopyTo($memory); $bytes = $memory.ToArray() } finally { $memory.Dispose() }
            } finally { $stream.Dispose() }
        } catch [IO.IOException] {
            $nativeError = Get-CapJournalNativeError $_.Exception
            if ($nativeError -notin @('80070002','80070003','80070020')) { throw }
            $observation = if ($nativeError -eq '80070020') { 'SharingViolation' } else { 'NotPublished' }
            if ($nativeError -ne '80070020' -and
                [CapNative]::IsExited($Run.Identity.Process.Handle, $Run.Identity.Pid)) {
                throw "Contained launcher exited without target receipt: $Path"
            }
        }
        if ($null -ne $bytes) {
            if ([DateTime]::UtcNow -ge $DeadlineUtc) { break }
            $record = $null
            try { $record = ConvertFrom-CapJournalBytes $bytes }
            catch [IO.IOException] {
                $class = $null
                for ($exception = $_.Exception; $null -ne $exception; $exception = $exception.InnerException) {
                    if ($exception.Data.Contains('CapJournalFailure')) { $class = $exception.Data['CapJournalFailure']; break }
                }
                if ($class -notin @('JournalEncoding','JournalParse')) { throw }
                $observation = 'MalformedReceiptJson'
            }
            $fields = @{ jobId = [string]; specSha256 = [string]; pid = [long]; creationFileTimeUtc = [long] }
            if ($Path -ieq $Run.ExitReceiptPath) { $fields.exitCode = [long]; $fields.kernelExited = [bool] }
            $complete = $record -is [pscustomobject]
            if ($complete) {
                foreach ($name in $fields.Keys) {
                    $property = $record.PSObject.Properties[$name]
                    if ($null -eq $property -or $null -eq $property.Value -or
                        -not $fields[$name].IsInstanceOfType($property.Value)) { $complete = $false; break }
                }
            }
            if ($complete) {
                if ($record.jobId -cne $Run.JobId -or $record.specSha256 -cne $Run.SpecSha256 -or
                    $record.pid -le 0 -or $record.creationFileTimeUtc -le 0 -or
                    ($null -ne $Run.TargetReceipt -and ($record.pid -ne $Run.TargetReceipt.pid -or
                        $record.creationFileTimeUtc -ne $Run.TargetReceipt.creationFileTimeUtc))) {
                    $failure = [IO.InvalidDataException]::new('ReceiptIdentityMismatch: contained target receipt binding differs.')
                    $failure.Data['CapCaptureCode'] = 'ReceiptIdentityMismatch'
                    throw $failure
                }
                if ([DateTime]::UtcNow -ge $DeadlineUtc) { break }
                return $record
            }
            $observation = 'MalformedReceiptJson'
        }
        Write-CapTrace -Command 'CapReceiptReadRetry' -Parameters @{
            Path = $Path; Attempt = $attempt; Observation = $observation; NativeHresult = $nativeError
        }
        $remaining = ($DeadlineUtc - [DateTime]::UtcNow).TotalMilliseconds
        if ($remaining -gt 0) { Start-Sleep -Milliseconds ([int][Math]::Min(20, [Math]::Ceiling($remaining))) }
    }
    $failure = [TimeoutException]::new("Contained target deadline reached: $Path; ReceiptDeadlineExceeded, last=$observation.")
    $failure.Data['CapCaptureCode'] = 'ReceiptDeadlineExceeded'
    $failure.Data['LastReceiptObservation'] = $observation
    $failure.Data['LastNativeHresult'] = $nativeError
    throw $failure
}

function Wait-CapJobTarget {
    [CmdletBinding()]
    param($Run, [DateTime]$DeadlineUtc)
    $record = Read-CapJobTargetRecord -Run $Run -Path $Run.ExitReceiptPath -DeadlineUtc $DeadlineUtc
    Assert-CapDataRecord $record @{ exitCode = [long]; kernelExited = [bool] } 'Contained target exit'
    if (-not $record.kernelExited -or $record.pid -ne $Run.TargetReceipt.pid -or
        $record.creationFileTimeUtc -ne $Run.TargetReceipt.creationFileTimeUtc) { throw 'Contained target exit generation differs.' }
    $Run.TargetExit = $record
    return $record
}

function Get-CapJobMemberProcess {
    param($Run,[int]$MemberPid)
    for ($attempt=0;$attempt -lt 8;$attempt++) {
        try { return [Diagnostics.Process]::GetProcessById($MemberPid) }
        catch [ArgumentException] {
            if ($MemberPid -notin [CapProcessJob]::Members($Run.Job)) {return $null}
            if ($attempt -eq 7) {throw 'Job member identity unavailable while still listed after bounded recheck.'}
            Start-Sleep -Milliseconds 25
        }
    }
    throw 'Unreachable job-member process retry state.'
}

function Get-CapJobMembers {
    [CmdletBinding()]
    param($Run)
    $members = [Collections.Generic.List[object]]::new()
    foreach ($memberPid in [CapProcessJob]::Members($Run.Job)) {
        if ($memberPid -eq $Run.Identity.Pid) { continue }
        $process = $null
        $process = Get-CapJobMemberProcess -Run $Run -MemberPid $memberPid
        if ($null -eq $process) {continue}
        $retained = $false
        try {
            $access = Read-CapProcessAccess -Process $process -Role 'job-member' `
                -CallSite 'Get-CapJobMembers.Snapshot' -ExpectedPid $memberPid
            if (-not [CapProcessJob]::Contains($Run.Job, $access.Handle)) {
                throw 'Census PID does not identify a held job-member generation.'
            }
            $snapshot = Read-CapProcessSnapshot -Process $process -Role 'job-member' `
                -CallSite 'Get-CapJobMembers.Snapshot' -ExpectedPid $memberPid
            if ($snapshot.IsExited) { continue }
            $existing = @($Run.Members | Where-Object { $_.Pid -eq $memberPid -and
                $_.CreationFileTimeUtc -eq $snapshot.CreationFileTimeUtc })
            if ($existing.Count -eq 1) { $members.Add($existing[0]); continue }
            $identity = Get-CapProcessIdentity -Process $process -ExpectedImagePath $snapshot.ImagePath -Role 'job-member'
            $identity | Add-Member -NotePropertyName JobId -NotePropertyValue $Run.JobId
            $Run.Members.Add($identity); $members.Add($identity); $retained = $true
        } finally { if (-not $retained) { $process.Dispose() } }
    }
    return @($members.ToArray())
}

function Close-CapJobLauncher {
    [CmdletBinding()]
    param($Run)
    if ($Run.CleanupComplete) { return $Run.OutputProof }
    $censusFailure = $null
    try { $null = Get-CapJobMembers -Run $Run }
    catch { $censusFailure = $_ }
    if ($null -ne $Run.TargetExit) { $null = $Run.Identity.Process.WaitForExit(250) }
    $terminationStartedUtc = [DateTimeOffset]::UtcNow.ToString('o')
    $terminationStartedTimestamp = [Diagnostics.Stopwatch]::GetTimestamp()
    [CapProcessJob]::Terminate($Run.Job)
    $remaining = [int][Math]::Max(0,[Math]::Floor(5000 -
        ([Diagnostics.Stopwatch]::GetTimestamp()-$terminationStartedTimestamp) * 1000.0 / [Diagnostics.Stopwatch]::Frequency))
    [CapProcessJob]::WaitForEmpty($Run.Job, $remaining)
    $jobEmptyObservedElapsedMilliseconds = ([Diagnostics.Stopwatch]::GetTimestamp()-$terminationStartedTimestamp) *
        1000.0 / [Diagnostics.Stopwatch]::Frequency
    $active = [CapProcessJob]::Active($Run.Job)
    if ($active -ne 0) { throw 'Contained job Active=0 was not observed before handle close.' }
    if (-not $Run.StdoutTask.Wait(2000) -or -not $Run.StderrTask.Wait(2000)) {
        throw 'Contained launcher raw stdout/stderr EOF was not reached.'
    }
    $files = [Collections.Generic.List[object]]::new()
    for ($index = 0; $index -lt $Run.OutputPaths.Count; $index++) {
        $path = $Run.OutputPaths[$index]
        $exclusive = [IO.File]::Open($path, [IO.FileMode]::Open, [IO.FileAccess]::Read, [IO.FileShare]::Read)
        $Run.ClosedOutputPins.Add($exclusive)
        $pin = $Run.OutputPins[$index]
        $pin.Position = 0; $exclusive.Position = 0
        $pinHash = (Get-FileHash -InputStream $pin -Algorithm SHA256).Hash
        $hash = (Get-FileHash -InputStream $exclusive -Algorithm SHA256).Hash
        if ($pin.Length -ne $exclusive.Length -or $pinHash -cne $hash) { throw 'Pinned owned output bytes differ.' }
        $files.Add([pscustomobject]@{ path = $path; length = [long]$exclusive.Length; sha256 = $hash })
    }
    $Run.OutputProof = [pscustomobject]@{
        kind = 'OWNED_FILES_JOB'; jobId = $Run.JobId; state = 'CLOSED'
        jobActive0 = $true; activeProcesses = [long]$active
        launcherPid = [long]$Run.Identity.Pid; launcherCreationFileTimeUtc = [long]$Run.Identity.CreationFileTimeUtc
        launcherStdoutEof = $true; launcherStderrEof = $true
        files = @($files.ToArray()); memberCount = [long]$Run.Members.Count
        censusProven = $null -eq $censusFailure
        transport = 'PRIVATE_TARGET_PIPE_PUMPS_TO_OWNED_FILES'
        targetPipeEofClaimed = $false
        terminationStartedUtc = $terminationStartedUtc
        terminationStartedTimestamp = $terminationStartedTimestamp
        terminationBudgetMilliseconds = 5000L
        jobEmptyObservedElapsedMilliseconds = $jobEmptyObservedElapsedMilliseconds
    }
    [CapProcessJob]::Close($Run.Job)
    $Run.Job = [IntPtr]::Zero
    $Run.CleanupComplete = $true
    if ($censusFailure) { throw "Contained job is empty but member census was unproved: $($censusFailure.Exception.Message)" }
    return $Run.OutputProof
}

function Assert-CapJobOutputProof {
    [CmdletBinding()]
    param([string]$Root, $Proof, [switch]$RetainStreams)
    Assert-CapDataRecord $Proof @{ kind = [string]; jobId = [string]; state = [string]
        jobActive0 = [bool]; activeProcesses = [long]; files = [array]
        launcherStdoutEof = [bool]; launcherStderrEof = [bool]; censusProven = [bool]
        launcherPid = [long]; launcherCreationFileTimeUtc = [long] } 'Job output proof'
    $null = [guid]::Parse($Proof.jobId)
    if ($Proof.kind -cne 'OWNED_FILES_JOB' -or $Proof.state -cne 'CLOSED' -or -not $Proof.jobActive0 -or
        $Proof.activeProcesses -ne 0 -or -not $Proof.launcherStdoutEof -or
        -not $Proof.launcherStderrEof -or -not $Proof.censusProven -or
        $Proof.launcherPid -le 0 -or $Proof.launcherCreationFileTimeUtc -le 0 -or
        $Proof.files.Count -ne 2) { throw 'Job output closure is unproved.' }
    $held = [Collections.Generic.List[IO.Stream]]::new()
    $keep = $false
    $paths = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
    try {
        foreach ($file in $Proof.files) {
            Assert-CapDataRecord $file @{ path = [string]; length = [long]; sha256 = [string] } 'Owned output bytes'
            $path = Assert-CapArtifactPath -Root $Root -Path $file.path
            if (-not $paths.Add($path) -or $file.length -lt 0 -or $file.sha256 -cnotmatch '\A[A-F0-9]{64}\z') {
                throw 'Invalid or duplicate owned output bytes.'
            }
            $stream = [IO.File]::Open($path, [IO.FileMode]::Open, [IO.FileAccess]::Read, [IO.FileShare]::Read)
            $held.Add($stream)
            if ($stream.Length -ne $file.length -or (Get-FileHash -InputStream $stream -Algorithm SHA256).Hash -cne $file.sha256) {
                throw 'Owned output bytes changed after closure.'
            }
        }
        if ($RetainStreams) { $keep = $true; return @($held.ToArray()) }
    } finally { if (-not $keep) { foreach ($stream in $held) { $stream.Dispose() } } }
}

function Write-CapTrace {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$Command,
        [System.Collections.IDictionary]$Parameters = @{}
    )
    if (-not $script:CapTracePath) { return }
    $values = [ordered]@{}
    foreach ($key in $Parameters.Keys) {
        $value = $Parameters[$key]
        $values[$key] = if ($null -eq $value -or $value -is [string] -or $value -is [ValueType] -or
            $value -is [string[]]) { $value }
        elseif ($value.PSObject.Properties['Pid'] -and $value.PSObject.Properties['CreationFileTimeUtc'] -and
            $value.PSObject.Properties['ExpectedImagePath'] -and $value.PSObject.Properties['Role']) {
            [ordered]@{ pid = $value.Pid; creationFileTimeUtc = $value.CreationFileTimeUtc
                expectedImagePath = $value.ExpectedImagePath; role = $value.Role }
        } else { $value.GetType().FullName }
    }
    $stack = @(Get-PSCallStack | Select-Object -Skip 1 -First 2 | ForEach-Object {
        [ordered]@{ command = $_.Command; file = $_.ScriptName; line = $_.ScriptLineNumber }
    })
    $line = [ordered]@{ utc = [DateTime]::UtcNow.ToString('o'); callerPid = $PID; callsites = $stack
        command = $Command; parameters = $values } | ConvertTo-Json -Depth 8 -Compress
    try {
        [IO.File]::AppendAllText($script:CapTracePath, $line + "`n", [Text.UTF8Encoding]::new($false))
    } catch [IO.IOException], [UnauthorizedAccessException] {
        if (-not @($script:CapTraceFailures | Where-Object command -CEQ $Command).Count) {
            $script:CapTraceFailures.Add([pscustomobject]@{
                command = $Command; path = $script:CapTracePath; failure = $_.Exception.ToString()
            })
            [Console]::Error.WriteLine("CAP_TRACE_FAILURE command=$Command path=$($script:CapTracePath): $($_.Exception.Message)")
        }
    }
}

function Get-CapTraceFailures {
    [CmdletBinding()]
    param()
    return @($script:CapTraceFailures.ToArray())
}

function Assert-CapArtifactPath {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$Root,
        [Parameter(Mandatory)][string]$Path
    )
    Write-CapTrace -Command $MyInvocation.MyCommand.Name -Parameters $PSBoundParameters
    foreach ($candidate in @($Root, $Path)) {
        if (-not [IO.Path]::IsPathFullyQualified($candidate) -or $candidate -notmatch '^[A-Za-z]:\\' -or
            $candidate.Substring(2).Contains(':') -or $candidate -match '(^|\\)\.\.?($|\\)') {
            throw 'Capture artifacts require explicit local absolute paths without traversal or device syntax.'
        }
        $ancestor = [IO.Path]::GetFullPath($candidate)
        while ($ancestor) {
            if (Test-Path -LiteralPath $ancestor) {
                $item = Get-Item -LiteralPath $ancestor -Force
                if (($item.Attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0) {
                    throw "Capture artifact path has a reparse-point ancestor: $ancestor"
                }
            }
            $ancestor = Split-Path -Parent $ancestor
        }
    }
    $rootFull = [IO.Path]::GetFullPath($Root).TrimEnd('\')
    if ($rootFull -ieq [IO.Path]::GetPathRoot($rootFull).TrimEnd('\') -or
        $rootFull -match '^C:\\gcs\\(?:cap|ia|ib|ic|id|ie)(?:\\|$)') {
        throw 'Capture output must use a dedicated caller-owned root, not a drive or preserved lane root.'
    }
    $full = [IO.Path]::GetFullPath($Path)
    if (-not $full.StartsWith($rootFull + '\', [StringComparison]::OrdinalIgnoreCase)) {
        throw "Capture artifact escaped the explicit owned root: $full"
    }
    return $full
}

function Assert-CapZmxLeasePath {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$ZmxDir,
        [Parameter(Mandatory)][string]$SessionName,
        [Parameter(Mandatory)][string]$Sid
    )
    Write-CapTrace -Command $MyInvocation.MyCommand.Name -Parameters @{
        ZmxDir = $ZmxDir; SessionName = $SessionName; SidLength = $Sid.Length
    }
    if (-not [IO.Path]::IsPathFullyQualified($ZmxDir) -or
        [string]::IsNullOrWhiteSpace($Sid) -or [string]::IsNullOrWhiteSpace($SessionName)) {
        throw [ArgumentException]::new('Zmx lease validation requires an absolute state directory, SID and session.')
    }
    $directory = [IO.Path]::GetFullPath($ZmxDir).TrimEnd('\')
    $sessionBytes = [Text.UTF8Encoding]::new($false, $true).GetBytes($SessionName)
    $sessionHex = [Convert]::ToHexString($sessionBytes).ToLowerInvariant()
    $length = ('{0}\ipc\{1}\{2}.endpoint.lease' -f $directory, $Sid, $sessionHex).Length
    if ($length -gt 240) {
        $failure = [IO.PathTooLongException]::new(
            "ZmxLeasePathTooLong: rendezvous lease requires $length characters; maximum is 240.")
        $failure.Data['CapCaptureCode'] = 'ZmxLeasePathTooLong'
        $failure.Data['LeasePathLength'] = $length
        $failure.Data['MaximumLeasePathLength'] = 240
        throw $failure
    }
    return [pscustomobject]@{
        ZmxDir = $directory; LeasePathLength = $length; MaximumLeasePathLength = 240
        SidLength = $Sid.Length; SessionUtf8Bytes = $sessionBytes.Length; SessionHexLength = $sessionHex.Length
    }
}

function Get-CapActionSpec {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][ValidateSet('actual-size', 'open-project', 'overview-destination', 'open-loop', 'file-exit',
            'quick-chats-destination','open-quick-chat','workspace-show-graph','workspace-toggle-panel',
            'workspace-restart-session','workspace-new-tab','workspace-split-right','workspace-split-down',
            'workspace-select-tab','workspace-close-tab',
            'wire-node','mark-entry','attention-action')][string]$Action,
        [string]$Name,
        [string]$SubjectId
    )
    Write-CapTrace -Command $MyInvocation.MyCommand.Name -Parameters $PSBoundParameters


    switch ($Action) {
        'actual-size' { return [pscustomobject]@{ AutomationId = 'actual-size'; AutomationIdPrefix = $null; Name = 'Actual size'; CommandId = $null } }
        'open-project' {
            if ([string]::IsNullOrWhiteSpace($Name)) { throw 'open-project requires a project name.' }
            return [pscustomobject]@{ AutomationId = $null; AutomationIdPrefix = 'open-project-'; Name = $Name; CommandId = $null }
        }
        'overview-destination' { return [pscustomobject]@{ AutomationId = 'overview-destination'; AutomationIdPrefix = $null; Name = 'Graph'; CommandId = $null } }
        'quick-chats-destination' { return [pscustomobject]@{AutomationId='quick-chats-destination';AutomationIdPrefix=$null;Name='Quick Chats';CommandId=$null} }
        'open-quick-chat' {
            if ($Name -cnotin @('Quick Chat capture fixture','Quick Chat history fixture')) { throw 'Unknown D fixture chat target.' }
            return [pscustomobject]@{AutomationId=$null;AutomationIdPrefix='quick-chat-card-';Name=$Name;CommandId=$null}
        }
        'workspace-show-graph' { return [pscustomobject]@{AutomationId=$null;AutomationIdPrefix='workspace-show-graph-';Name='Show in Graph';CommandId=$null} }
        'workspace-toggle-panel' {
            if ($Name -cnotin @('Expand loop panel','Collapse loop panel')) { throw 'Normal panel action requires its exact current state.' }
            return [pscustomobject]@{AutomationId=$null;AutomationIdPrefix='workspace-toggle-panel-';Name=$Name;CommandId=$null}
        }
        'workspace-restart-session' {
            if ($SubjectId -cne '11111111-1111-4111-8111-000000000001') {throw 'Matched Restart requires its exact declared loop owner.'}
            return [pscustomobject]@{AutomationId=(Get-CapMatchedAutomationId "workspace-restart-session:$SubjectId")
                AutomationIdPrefix=$null;Name='Restart session';CommandId=$null}
        }
        'workspace-new-tab' {return [pscustomobject]@{AutomationId=(Get-CapMatchedAutomationId 'workspace-new-tab:control')
            AutomationIdPrefix=$null;Name='New Tab';CommandId=$null}}
        'workspace-split-right' {return [pscustomobject]@{AutomationId=(Get-CapMatchedAutomationId 'workspace-split-right:control')
            AutomationIdPrefix=$null;Name='Split Right';CommandId=$null}}
        'workspace-split-down' {return [pscustomobject]@{AutomationId=(Get-CapMatchedAutomationId 'workspace-split-down:control')
            AutomationIdPrefix=$null;Name='Split Down';CommandId=$null}}
        'workspace-select-tab' {
            if ($SubjectId -cnotmatch '^(?:[0-9]|1[01])$' -or [string]::IsNullOrWhiteSpace($Name)) {throw 'Matched tab selection requires its bounded index and actual name.'}
            return [pscustomobject]@{AutomationId=(Get-CapMatchedAutomationId "workspace-tab:$SubjectId")
                AutomationIdPrefix=$null;Name=$Name;CommandId=$null}
        }
        'workspace-close-tab' {
            if ($SubjectId -cnotmatch '^(?:[0-9]|1[01])$') {throw 'Matched tab close requires its bounded index.'}
            return [pscustomobject]@{AutomationId=(Get-CapMatchedAutomationId "workspace-tab-close:$SubjectId")
                AutomationIdPrefix=$null;Name='Close tab';CommandId=$null}
        }
        'wire-node' {
            if ($SubjectId -cnotmatch '^wire-node:.+:[0-9A-Fa-f-]{36}$') {
                throw 'Wire it up requires its exact stable control identity.'
            }
            return [pscustomobject]@{AutomationId=(Get-CapMatchedAutomationId $SubjectId)
                AutomationIdPrefix=$null;Name='Wire it up';CommandId=$null}
        }
        'mark-entry' {
            if ($SubjectId -cnotmatch '^mark-entry:.+:[0-9A-Fa-f-]{36}$') {
                throw 'Mark as entry requires its exact stable control identity.'
            }
            return [pscustomobject]@{AutomationId=(Get-CapMatchedAutomationId $SubjectId)
                AutomationIdPrefix=$null;Name='Mark as entry';CommandId=$null}
        }
        'attention-action' {
            if ($SubjectId -cnotmatch '^attention-action:.+:[0-9A-Fa-f-]{36}$') {
                throw 'Inspect requires its exact stable attention control identity.'
            }
            return [pscustomobject]@{AutomationId=(Get-CapMatchedAutomationId $SubjectId)
                AutomationIdPrefix=$null;Name='Inspect';CommandId=$null}
        }
        'open-loop' {
            if ([string]::IsNullOrWhiteSpace($Name)) { throw 'open-loop requires a loop name.' }
            return [pscustomobject]@{ AutomationId = $null; AutomationIdPrefix = 'canvas-card-'; Name = $Name; CommandId = $null }
        }
        'file-exit' { return [pscustomobject]@{ AutomationId = $null; AutomationIdPrefix = $null; Name = $null; CommandId = 4104 } }
    }
}

function Assert-CapFixtureMapping {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$Root,
        [Parameter(Mandatory)][string]$FixturePath,
        [Parameter(Mandatory)][string]$SourcePath,
        [Parameter(Mandatory)][string]$MappingPath,
        [Parameter(Mandatory)][ValidatePattern('^[A-Fa-f0-9]{64}$')][string]$ExpectedMappingSha256,
        [Parameter(Mandatory)][ValidatePattern('^[A-Fa-f0-9]{64}$')][string]$ExpectedSourceSha256,
        [Parameter(Mandatory)][string]$OriginalRoot,
        [ValidateSet('B_FIVE_SCENES_V1','D_QUICK_CHAT_V1','S_MATCHED_V12_V1','S_MATCHED_V12_DPI_V1')]
        [string]$SceneAdapter = 'B_FIVE_SCENES_V1',
        [string]$ExpectedPeerSha256
    )
    Write-CapTrace -Command $MyInvocation.MyCommand.Name -Parameters $PSBoundParameters
    $FixturePath = Assert-CapArtifactPath -Root $Root -Path $FixturePath
    $SourcePath = Assert-CapArtifactPath -Root $Root -Path $SourcePath
    $MappingPath = Assert-CapArtifactPath -Root $Root -Path $MappingPath
    $mappingHash = (Get-FileHash -LiteralPath $MappingPath -Algorithm SHA256).Hash
    $sourceHash = (Get-FileHash -LiteralPath $SourcePath -Algorithm SHA256).Hash
    $fixtureHash = (Get-FileHash -LiteralPath $FixturePath -Algorithm SHA256).Hash
    if ($mappingHash -ne $ExpectedMappingSha256 -or $sourceHash -ne $ExpectedSourceSha256) {
        throw 'Fixture mapping/source does not match its exact trusted hashes.'
    }
    $mapping = Get-Content -LiteralPath $MappingPath -Raw | ConvertFrom-Json -DateKind String
    $isD = $SceneAdapter -ceq 'D_QUICK_CHAT_V1'
    $isS = $SceneAdapter -cin @('S_MATCHED_V12_V1','S_MATCHED_V12_DPI_V1')
    $graphCount = if ($isD -or $isS) {1} else {2}
    $nodeCount = if ($isS) {8} elseif ($isD) {2} else {10}
    if ($mapping.sourcePath -cne (Join-Path $OriginalRoot 'fixture.json') -or
        $mapping.sourceSha256 -ne $ExpectedSourceSha256 -or
        $mapping.copiedSourcePath -cne $SourcePath -or $mapping.rewrittenFixturePath -cne $FixturePath -or
        $mapping.rewrittenFixtureSha256 -ne $fixtureHash -or
        $mapping.pathPrefixMap.from -cne $OriginalRoot -or
        $mapping.pathPrefixMap.to -cne (Join-Path $Root 'fixtures\projects') -or
        $mapping.graphs -ne $graphCount -or $mapping.topLevelNodes -ne $nodeCount -or $mapping.pathsRewritten -ne $true) {
        throw 'Fixture mapping does not bind the exact source and rewritten owned-root fixture.'
    }
    $source = Get-Content -LiteralPath $SourcePath -Raw | ConvertFrom-Json -DateKind String
    $fixture = Get-Content -LiteralPath $FixturePath -Raw | ConvertFrom-Json -DateKind String
    if ($source.graphs.Count -ne $graphCount -or $fixture.graphs.Count -ne $graphCount -or
        ($source.graphs | ForEach-Object { $_.nodes.Count } | Measure-Object -Sum).Sum -ne $nodeCount -or
        ($fixture.graphs | ForEach-Object { $_.nodes.Count } | Measure-Object -Sum).Sum -ne $nodeCount) {
        throw 'Fixture mapping changed the two-graph/ten-node capture contract.'
    }
    foreach ($index in 0..($graphCount-1)) {
        $sourceProject = $source.graphs[$index].project
        $mappedProject = $fixture.graphs[$index].project
        if ($sourceProject.path -cne (Join-Path $OriginalRoot $sourceProject.name) -or
            $mappedProject.name -cne $sourceProject.name -or
            $mappedProject.path -cne (Join-Path (Join-Path $Root 'fixtures\projects') $sourceProject.name) -or
            $fixture.graphs[$index].nodes.Count -ne $source.graphs[$index].nodes.Count) {
            throw "Fixture mapping changed graph identity, owned project path, or node count at index $index."
        }
    }
    $projectsRoot = Join-Path $Root 'fixtures\projects'
    $visit = {
        param($Value)
        if ($Value -is [string]) {
            if ($Value -match '^[A-Za-z]:[\\/]') {
                $path = [IO.Path]::GetFullPath($Value)
                if ($path -ine $projectsRoot -and
                    -not $path.StartsWith($projectsRoot + '\', [StringComparison]::OrdinalIgnoreCase)) {
                    throw 'Fixture contains a foreign or unrewritten embedded path.'
                }
                $null = Assert-CapArtifactPath -Root $Root -Path $Value
            }
        } elseif ($Value -is [array]) {
            foreach ($item in $Value) { & $visit $item }
        } elseif ($Value -is [pscustomobject]) {
            foreach ($property in $Value.PSObject.Properties) { & $visit $property.Value }
        }
    }
    & $visit $fixture
    $originalEscaped = ($OriginalRoot | ConvertTo-Json -Compress).Trim('"')
    $ownedEscaped = ($projectsRoot | ConvertTo-Json -Compress).Trim('"')
    $expectedFixture = [IO.File]::ReadAllText($SourcePath).Replace($originalEscaped, $ownedEscaped) |
        ConvertFrom-Json -DateKind String | ConvertTo-Json -Depth 40 -Compress
    if (($fixture | ConvertTo-Json -Depth 40 -Compress) -cne $expectedFixture) {
        throw 'Rewritten fixture differs from the source beyond the complete owned-prefix substitution.'
    }
    if ($isD) {
        if ($mapping.quickChats -ne 2 -or $mapping.layouts -ne 3) { throw 'D fixture mapping requires two chats and three layouts.' }
        Assert-CapDFixture -Fixture $fixture -ProjectRoot $projectsRoot
    }
    if ($isS) {$null=Assert-CapMatchedFixture -Fixture $fixture -ProjectRoot $projectsRoot}
    $peerPath = Assert-CapArtifactPath -Root $Root -Path (Join-Path $Root 'inputs\offline-peer-source.ps1')
    $peerBytes = [IO.File]::ReadAllBytes($peerPath)
    $canonicalPeer = [Text.UTF8Encoding]::new($false).GetBytes($(if ($isD) {Get-CapDPeerSource} else {Get-CapBPeerSource}))
    if ($ExpectedPeerSha256 -notmatch '^[A-Fa-f0-9]{64}$' -or
        [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData($peerBytes)) -ne $ExpectedPeerSha256 -or
        -not [Linq.Enumerable]::SequenceEqual[byte]($peerBytes,$canonicalPeer)) {
        $lane = if ($isD) {'D'} else {'B'}
        throw "$lane peer bytes differ from the hash-bound same-module fixture peer."
    }
    return [pscustomobject]@{ FixtureSha256 = $fixtureHash; SourceSha256 = $sourceHash; MappingSha256 = $mappingHash }
}

function Assert-CapUiaProcessIds {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][ValidateRange(1, 2147483647)][int]$ExpectedProcessId,
        [Parameter(Mandatory)][int[]]$ObservedProcessIds
    )
    Write-CapTrace -Command $MyInvocation.MyCommand.Name -Parameters $PSBoundParameters


    foreach ($observedProcessId in $ObservedProcessIds) {
        if ($observedProcessId -le 0 -or $observedProcessId -ne $ExpectedProcessId) {
            throw "UIA subtree process $observedProcessId does not match owned PID $ExpectedProcessId."
        }
    }
    return $true
}

function Write-CapSelectorRefusal {
    param($Candidates, [bool]$CandidatesObserved, [Nullable[int]]$ExpectedProcessId, [string]$Name,
        [string]$AutomationId, [string]$AutomationIdPrefix, [bool]$AllowOffscreen,
        [Management.Automation.ErrorRecord]$Refusal, $Context, $TerminalObservation)
    if (-not $script:CapTracePath) { return }
    try {
        $propertyReadStartedUtc = [DateTime]::UtcNow.ToString('o')
        function Limit-RefusalString {
            param([string]$Value, [int]$Limit = 512)
            $length = $Value.Length
            $take = [Math]::Min($length, $Limit)
            if ($take -gt 0 -and $take -lt $length -and [char]::IsHighSurrogate($Value[$take - 1])) { $take-- }
            $text = [Text.StringBuilder]::new($take)
            $replaced = $false
            for ($i = 0; $i -lt $take; $i++) {
                $character = $Value[$i]
                if ([char]::IsHighSurrogate($character) -and $i + 1 -lt $take -and [char]::IsLowSurrogate($Value[$i + 1])) {
                    $null = $text.Append($character).Append($Value[++$i])
                } elseif ([char]::IsSurrogate($character)) {
                    $null = $text.Append([char]0xfffd)
                    $replaced = $true
                } else { $null = $text.Append($character) }
            }
            return [ordered]@{ value = $text.ToString(); originalLength = $length; truncated = ($take -lt $length)
                invalidSurrogatesReplaced = $replaced }
        }
        function Read-RefusalField {
            param($Object, [string]$Property, [string]$Kind = 'String', [int]$Limit = 512)
            $record = [ordered]@{ status = 'Missing'; value = $null; propertyReadSucceeded = $null }
            $raw = $null
            try {
                if ($null -ne $Object -and $Object.PSObject.Properties[$Property]) {
                    $raw = $Object.PSObject.Properties[$Property].get_Value()
                    $record.propertyReadSucceeded = $true
                    if ($null -eq $raw) { $record.status = 'Null' }
                    else {
                        $record.status = 'Value'
                        switch ($Kind) {
                            'Current' { }
                            'Int' {
                                if (($raw -isnot [int] -and $raw -isnot [long]) -or
                                    $raw -lt [int]::MinValue -or $raw -gt [int]::MaxValue) { throw 'Not an Int32 primitive.' }
                                $record.value = [int]$raw
                            }
                            'Long' {
                                if ($raw -isnot [int] -and $raw -isnot [long]) { throw 'Not an Int64 primitive.' }
                                $record.value = [long]$raw
                            }
                            'Bool' {
                                if ($raw -isnot [bool]) { throw 'Not a Boolean primitive.' }
                                $record.value = $raw
                            }
                            'Rectangle' {
                                $rectangle = [ordered]@{}
                                $numbers = [ordered]@{}
                                foreach ($part in @('Left','Top','Width','Height')) {
                                    $partProperty = $raw.PSObject.Properties[$part]
                                    if ($null -eq $partProperty) { throw "Rectangle property '$part' is missing." }
                                    $number = [double]$partProperty.get_Value()
                                    $numbers[$part] = $number
                                    $rectangle[$part] = if ([double]::IsNaN($number)) {
                                        [ordered]@{ numberKind = 'NaN' }
                                    } elseif ([double]::IsPositiveInfinity($number)) {
                                        [ordered]@{ numberKind = 'PositiveInfinity' }
                                    } elseif ([double]::IsNegativeInfinity($number)) {
                                        [ordered]@{ numberKind = 'NegativeInfinity' }
                                    } else { $number }
                                }
                                $record.value = $rectangle
                                $record.rectangleKind = if ([double]::IsPositiveInfinity($numbers.Left) -and
                                    [double]::IsPositiveInfinity($numbers.Top) -and
                                    [double]::IsNegativeInfinity($numbers.Width) -and
                                    [double]::IsNegativeInfinity($numbers.Height)) { 'Empty' } else { 'Rectangle' }
                            }
                            default {
                                $text = if ($Kind -ceq 'ControlType' -and $raw -isnot [string]) {
                                    [string]$raw.ProgrammaticName
                                } else { [string]$raw }
                                $bounded = Limit-RefusalString $text $Limit
                                $record.value = $bounded.value
                                $record.originalLength = $bounded.originalLength
                                $record.truncated = $bounded.truncated
                                $record.invalidSurrogatesReplaced = $bounded.invalidSurrogatesReplaced
                            }
                        }
                    }
                }
            } catch {
                $record.status = 'ReadError'
                $record.value = $null
                $record.propertyReadSucceeded = $false
                $record.error = Limit-RefusalString $_.Exception.Message 256
                $record.errorType = (Limit-RefusalString $_.Exception.GetType().FullName 128).value
            }
            return [pscustomobject]@{ Raw = $raw; Record = $record }
        }
        $counts = [ordered]@{ total = $null; processOwned = $null; nameMatch = $null; automationIdMatch = $null
            prefixMatch = $null; visible = $null; bounds = $null }
        $stageErrors = [ordered]@{ processOwned = 0; nameMatch = 0; automationIdMatch = 0; prefixMatch = 0; visible = 0; bounds = 0 }
        $sample = [Collections.Generic.List[object]]::new()
        $pids = [Collections.Generic.HashSet[int]]::new()
        $pidSample = [Collections.Generic.List[int]]::new()
        $rawPidCount = 0
        $pidUnavailableCount = 0
        if ($CandidatesObserved) {
            foreach ($key in @($counts.Keys)) { $counts[$key] = 0 }
            $index = 0
            foreach ($candidate in $Candidates) {
                $counts.total++
                $current = $candidate
                $currentStatus = 'Value'
                $currentRecord = [ordered]@{ status = 'DirectCandidate'; propertyReadSucceeded = $null }
                if ($null -eq $candidate) { $currentStatus = 'Null' }
                elseif ($candidate.PSObject.Properties['Current']) {
                    $reading = Read-RefusalField $candidate 'Current' 'Current'
                    $current = $reading.Raw
                    $currentRecord = $reading.Record
                    $currentStatus = $reading.Record.status
                }
                $fields = [ordered]@{}
                foreach ($spec in @(
                    @('Name','String',512), @('AutomationId','String',512), @('ProcessId','Int',512),
                    @('IsOffscreen','Bool',512), @('BoundingRectangle','Rectangle',512), @('ControlType','ControlType',128)
                )) {
                    $field = Read-RefusalField $current $spec[0] $spec[1] $spec[2]
                    if ($currentStatus -ceq 'ReadError') {
                        $field.Record.status = 'ReadError'
                        $field.Record.propertyReadSucceeded = $false
                        $field.Record.error = $currentRecord.error
                        $field.Record.errorType = $currentRecord.errorType
                    }
                    $fields[$spec[0]] = $field
                }
                $pidField = $fields.ProcessId
                if ($pidField.Record.status -ceq 'Value') {
                    $rawPidCount++
                    if ($pids.Add([int]$pidField.Raw) -and $pidSample.Count -lt 64) { $pidSample.Add([int]$pidField.Raw) }
                } else { $pidUnavailableCount++ }
                $eligible = $true
                $rank = 0
                foreach ($stage in @('processOwned','nameMatch','automationIdMatch','prefixMatch','visible','bounds')) {
                    if (-not $eligible) { break }
                    $fieldName = switch ($stage) {
                        'processOwned' { 'ProcessId' }
                        'nameMatch' { 'Name' }
                        'automationIdMatch' { 'AutomationId' }
                        'prefixMatch' { 'AutomationId' }
                        'visible' { 'IsOffscreen' }
                        'bounds' { 'BoundingRectangle' }
                    }
                    $inactive = ($stage -ceq 'automationIdMatch' -and -not $AutomationId) -or
                        ($stage -ceq 'prefixMatch' -and -not $AutomationIdPrefix) -or
                        ($stage -ceq 'visible' -and $AllowOffscreen)
                    $field = $fields[$fieldName]
                    if (-not $inactive -and $field.Record.status -in @('Missing','ReadError')) {
                        $stageErrors[$stage]++
                        $eligible = $false
                        break
                    }
                    $eligible = $inactive -or $(switch ($stage) {
                        'processOwned' { $field.Record.status -ceq 'Value' -and [int]$field.Raw -eq $ExpectedProcessId -and [int]$field.Raw -gt 0 }
                        'nameMatch' { [string]$field.Raw -ceq $Name }
                        'automationIdMatch' { [string]$field.Raw -ceq $AutomationId }
                        'prefixMatch' { ([string]$field.Raw).StartsWith($AutomationIdPrefix, [StringComparison]::Ordinal) }
                        'visible' { -not [bool]$field.Raw }
                        'bounds' { -not ($null -eq $field.Raw -or $field.Raw.Width -le 0 -or $field.Raw.Height -le 0) }
                    })
                    if ($eligible) { $counts[$stage]++; $rank++ }
                }
                $row = [ordered]@{ sourceIndex = $index; passedStages = $rank; currentStatus = $currentStatus
                    current = $currentRecord }
                foreach ($key in $fields.Keys) { $row[$key] = $fields[$key].Record }
                $sample.Add([pscustomobject]$row)
                if ($sample.Count -gt 16) {
                    $worst = 0
                    for ($i = 1; $i -lt $sample.Count; $i++) {
                        if ($sample[$i].passedStages -lt $sample[$worst].passedStages -or
                            ($sample[$i].passedStages -eq $sample[$worst].passedStages -and
                                $sample[$i].sourceIndex -gt $sample[$worst].sourceIndex)) { $worst = $i }
                    }
                    $sample.RemoveAt($worst)
                }
                $index++
            }
        }
        $held = [ordered]@{ status = 'NotObserved' }
        if ($null -ne $Context) {
            $held = [ordered]@{ status = 'Observed'; rootHandle = $null; rootProcessId = $Context.RootProcessId
                rootProcessIdStatus = if ($null -eq $Context.RootProcessId) { 'NotObserved' } else { 'Observed' }
                parameterSet = [string]$Context.ParameterSet; scope = [string]$Context.Scope
                identity = [ordered]@{} }
            if ($null -ne $Context.RootHandle) { $held.rootHandle = $Context.RootHandle.ToInt64() }
            foreach ($property in @('Pid','CreationFileTimeUtc','ExpectedImagePath','Role')) {
                $kind = if ($property -ceq 'Pid') { 'Int' } elseif ($property -ceq 'CreationFileTimeUtc') { 'Long' } else { 'String' }
                $held.identity[$property] = (Read-RefusalField $Context.ProcessIdentity $property $kind).Record
            }
        }
        $complete = $CandidatesObserved
        foreach ($key in $stageErrors.Keys) { if ($stageErrors[$key] -gt 0) { $complete = $false } }
        $diagnostic = [ordered]@{
            schema = 'CapSelectorRefusal/1'
            evidenceKind = if ($null -ne $TerminalObservation) { 'TERMINAL_LAST_POLL_SNAPSHOT' } else { 'DIRECT_SELECTOR_REFUSAL' }
            terminalObservation = $TerminalObservation
            propertyReadStartedUtc = $propertyReadStartedUtc
            selector = [ordered]@{ Name = Limit-RefusalString $Name; AutomationId = Limit-RefusalString $AutomationId
                AutomationIdPrefix = Limit-RefusalString $AutomationIdPrefix; allowOffscreen = $AllowOffscreen }
            expectedProcessId = $ExpectedProcessId; heldContext = $held
            refusal = [ordered]@{ type = $Refusal.Exception.GetType().FullName
                message = (Limit-RefusalString $Refusal.Exception.Message 1024).value
                messageLength = $Refusal.Exception.Message.Length; messageTruncated = ($Refusal.Exception.Message.Length -gt 1024) }
            candidatesObserved = $CandidatesObserved; stageCounts = $counts; stageReadErrors = $stageErrors
            stageCountsComplete = $complete
            samplePolicy = 'deepest-passed-stage-then-source-index'; candidateLimit = 16
            candidateSampleCount = $sample.Count
            candidatesOmitted = if ($CandidatesObserved) { $counts.total - $sample.Count } else { $null }
            candidates = @($sample | Sort-Object @{ Expression = 'passedStages'; Descending = $true }, sourceIndex)
            observedProcessIds = @($pidSample.ToArray()); observedProcessIdLimit = 64
            observedProcessIdRawCount = $rawPidCount; observedProcessIdDistinctCount = $pids.Count
            observedProcessIdSampleCount = $pidSample.Count; observedProcessIdsTruncated = ($pids.Count -gt 64)
            observedProcessIdsComplete = ($CandidatesObserved -and $pidUnavailableCount -eq 0 -and $pids.Count -le 64)
            observedProcessIdUnavailableCount = $pidUnavailableCount
        }
        $json = ConvertTo-Json -InputObject $diagnostic -Depth 16 -Compress
        Write-CapTrace -Command 'CapSelectorRefusal' -Parameters @{ diagnosticJson = $json }
    } catch {
        if (-not @($script:CapTraceFailures | Where-Object command -CEQ 'CapSelectorRefusal').Count) {
            $script:CapTraceFailures.Add([pscustomobject]@{
                command = 'CapSelectorRefusal'; path = $script:CapTracePath; failure = $_.Exception.ToString()
            })
            [Console]::Error.WriteLine("CAP_TRACE_FAILURE command=CapSelectorRefusal: $($_.Exception.Message)")
        }
    }
}

function Write-CapTerminalSelectorRefusal {
    [CmdletBinding()]
    param($Snapshot, [Management.Automation.ErrorRecord]$Refusal, [Nullable[DateTime]]$PollUtc,
        [DateTime]$DeadlineUtc, [IntPtr]$Window, $ProcessIdentity, [string]$Name,
        [string]$AutomationId, [string]$AutomationIdPrefix, [switch]$AllowOffscreen)
    if (-not $script:CapTracePath) { return }
    if ($null -ne $Snapshot) {
        if ($Snapshot.EmissionAttempted) { return }
        $Snapshot.EmissionAttempted = $true
    } else {
        $Snapshot = @{ Candidates = $null; CandidatesObserved = $false
            ExpectedProcessId = $null; Name = $Name; AutomationId = $AutomationId
            AutomationIdPrefix = $AutomationIdPrefix; AllowOffscreen = $AllowOffscreen.IsPresent
            Context = @{ RootHandle = $Window; RootProcessId = $null; ProcessIdentity = $ProcessIdentity
                Scope = 'Descendants'; ParameterSet = 'Window' } }
    }
    Write-CapSelectorRefusal -Candidates $Snapshot.Candidates -CandidatesObserved $Snapshot.CandidatesObserved `
        -ExpectedProcessId $Snapshot.ExpectedProcessId -Name $Snapshot.Name -AutomationId $Snapshot.AutomationId `
        -AutomationIdPrefix $Snapshot.AutomationIdPrefix -AllowOffscreen $Snapshot.AllowOffscreen `
        -Refusal $Refusal -Context $Snapshot.Context -TerminalObservation ([ordered]@{
            lastPollUtc = if ($null -ne $PollUtc) { $PollUtc.ToString('o') } else { $null }
            waitDeadlineUtc = $DeadlineUtc.ToString('o'); failureObservedUtc = [DateTime]::UtcNow.ToString('o')
            meaning = 'Last poll references; property values are read after terminal failure, not frozen at poll time.'
        })
}

function Wait-CapAutomationElement {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][IntPtr]$Window,
        [Parameter(Mandatory)]$ProcessIdentity,
        [Parameter(Mandatory)][string]$Name,
        [string]$AutomationId,
        [string]$AutomationIdPrefix,
        [switch]$AllowOffscreen,
        [Parameter(Mandatory)][DateTime]$DeadlineUtc,
        [Parameter(Mandatory)][scriptblock]$FindElement,
        [scriptblock]$BeforePoll
    )
    $lastSnapshot = $null
    $lastPollUtc = $null
    try {
        while ([DateTime]::UtcNow -lt $DeadlineUtc) {
            if ($BeforePoll) { & $BeforePoll }
            $lastPollUtc = [DateTime]::UtcNow
            try {
                return & $FindElement ([ref]$lastSnapshot)
            } catch {
                if ($_.Exception.Message -notmatch 'found=0\.') { throw }
                $remainingMilliseconds = ($DeadlineUtc - [DateTime]::UtcNow).TotalMilliseconds
                if ($remainingMilliseconds -ge 1) {
                    Start-Sleep -Milliseconds ([Math]::Min(100, [Math]::Floor($remainingMilliseconds)))
                }
            }
        }
        throw "UIA element '$Name' did not become available before the reserved deadline."
    } catch {
        Write-CapTerminalSelectorRefusal -Snapshot $lastSnapshot -Refusal $_ -PollUtc $lastPollUtc `
            -DeadlineUtc $DeadlineUtc -Window $Window -ProcessIdentity $ProcessIdentity `
            -Name $Name -AutomationId $AutomationId -AutomationIdPrefix $AutomationIdPrefix -AllowOffscreen:$AllowOffscreen
        throw
    }
}

function Get-CapActionDeadline {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][DateTime]$WorkerDeadlineUtc,
        [DateTimeOffset]$NowUtc = [DateTimeOffset]::UtcNow,
        [ValidateRange(1, 300)][int]$MaximumWaitSeconds = 10,
        [ValidateRange(1, 300)][int]$CleanupReserveSeconds = 30
    )
    Write-CapTrace -Command $MyInvocation.MyCommand.Name -Parameters $PSBoundParameters

    if ($WorkerDeadlineUtc.Kind -ne [DateTimeKind]::Utc) {
        throw 'Action deadline requires an explicitly UTC worker deadline.'
    }
    $now = $NowUtc.ToUniversalTime()
    $workerDeadline = [DateTimeOffset]::new($WorkerDeadlineUtc)
    $reservedDeadline = $workerDeadline.AddSeconds(-($CleanupReserveSeconds + 1))
    $cappedDeadline = $now.AddSeconds($MaximumWaitSeconds)
    $actionDeadline = if ($cappedDeadline -lt $reservedDeadline) { $cappedDeadline } else { $reservedDeadline }
    if ($actionDeadline -le $now) {
        throw 'Insufficient action wait budget before the worker cleanup and journal reserve.'
    }
    return $actionDeadline.UtcDateTime
}

function Resolve-CapAutomationCandidate {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][object[]]$Candidates,
        [Parameter(Mandatory)][ValidateRange(1, 2147483647)][int]$ExpectedProcessId,
        [Parameter(Mandatory)][string]$Name,
        [string]$AutomationId,
        [string]$AutomationIdPrefix,
        [switch]$AllowOffscreen,
        [System.Collections.IDictionary]$RefusalContext,
        [ref]$RefusalSnapshot
    )
    $traceParameters = [ordered]@{}
    foreach ($key in $PSBoundParameters.Keys) {
        if ($key -cnotin @('RefusalContext','RefusalSnapshot')) { $traceParameters[$key] = $PSBoundParameters[$key] }
    }
    Write-CapTrace -Command $MyInvocation.MyCommand.Name -Parameters $traceParameters

    try {
    $found = [Collections.Generic.List[object]]::new()
    foreach ($candidate in $Candidates) {
        if ($null -eq $candidate) { throw 'UIA resolver returned a null candidate.' }
        $current = if ($candidate.PSObject.Properties['Current']) { $candidate.Current } else { $candidate }
        $null = Assert-CapUiaProcessIds -ExpectedProcessId $ExpectedProcessId -ObservedProcessIds @([int]$current.ProcessId)
        if ([string]$current.Name -cne $Name) { continue }
        if ($AutomationId -and [string]$current.AutomationId -cne $AutomationId) { continue }
        if ($AutomationIdPrefix -and -not ([string]$current.AutomationId).StartsWith($AutomationIdPrefix, [StringComparison]::Ordinal)) { continue }
        if (-not $AllowOffscreen -and [bool]$current.IsOffscreen) { continue }
        $rect = $current.BoundingRectangle
        if ($null -eq $rect -or $rect.Width -le 0 -or $rect.Height -le 0) { continue }
        $found.Add($candidate)
    }
    if ($found.Count -ne 1) {
        throw "Expected exactly one visible UIA element Name='$Name' id='$AutomationId' prefix='$AutomationIdPrefix'; found=$($found.Count)."
    }
    return $found[0]
    } catch {
        if ($script:CapTracePath) {
            if ($null -ne $RefusalSnapshot) {
                $RefusalSnapshot.Value = @{ Candidates = $Candidates; CandidatesObserved = $true; ExpectedProcessId = $ExpectedProcessId
                    Name = $Name; AutomationId = $AutomationId; AutomationIdPrefix = $AutomationIdPrefix
                    AllowOffscreen = $AllowOffscreen.IsPresent; Context = $RefusalContext; EmissionAttempted = $false }
            } else {
                Write-CapSelectorRefusal -Candidates $Candidates -CandidatesObserved $true -ExpectedProcessId $ExpectedProcessId `
                    -Name $Name -AutomationId $AutomationId -AutomationIdPrefix $AutomationIdPrefix `
                    -AllowOffscreen $AllowOffscreen.IsPresent -Refusal $_ -Context $RefusalContext
            }
        }
        throw
    }
}

function Find-CapAutomationElement {
    [CmdletBinding(DefaultParameterSetName = 'Window')]
    param(
        [Parameter(Mandatory, ParameterSetName = 'Window')][IntPtr]$RootHandle,
        [Parameter(Mandatory)][object]$ProcessIdentity,
        [Parameter(Mandatory, ParameterSetName = 'Element')][System.Windows.Automation.AutomationElement]$Parent,
        [int]$ExpectedProcessId = 0,
        [Parameter(Mandatory)][string]$Name,
        [string]$AutomationId,
        [string]$AutomationIdPrefix,
        [System.Windows.Automation.TreeScope]$Scope = [System.Windows.Automation.TreeScope]::Descendants,
        [switch]$AllowOffscreen,
        [ref]$RefusalSnapshot
    )
    $traceParameters = [ordered]@{}
    foreach ($key in $PSBoundParameters.Keys) {
        if ($key -cne 'RefusalSnapshot') { $traceParameters[$key] = $PSBoundParameters[$key] }
    }
    Write-CapTrace -Command $MyInvocation.MyCommand.Name -Parameters $traceParameters


    $resolving = $false
    $rootProcessId = $null
    try {
    $rootElement = if ($PSCmdlet.ParameterSetName -eq 'Window') {
        [System.Windows.Automation.AutomationElement]::FromHandle($RootHandle)
    } else {
        $Parent
    }
    if ($null -eq $rootElement) { throw 'UIA root is unavailable.' }
    if ($PSCmdlet.ParameterSetName -eq 'Window') {
        $null = Assert-CapRootProcess -RootHandle $RootHandle -ProcessIdentity $ProcessIdentity
    } else {
        $verified = Assert-CapProcessIdentity -Identity $ProcessIdentity
        if ($verified.State -ne 'Live') { throw "UIA parent process PID $($ProcessIdentity.Pid) is no longer live." }
    }
    $rootProcessId = [int]$rootElement.Current.ProcessId
    if ($ExpectedProcessId -le 0) { $ExpectedProcessId = [int]$ProcessIdentity.Pid }
    if ($ExpectedProcessId -ne [int]$ProcessIdentity.Pid) {
        throw "Expected UIA PID $ExpectedProcessId does not match held window generation PID $($ProcessIdentity.Pid)."
    }
    $null = Assert-CapUiaProcessIds -ExpectedProcessId $ExpectedProcessId -ObservedProcessIds @($rootProcessId)
    $elements = $rootElement.FindAll($Scope, [System.Windows.Automation.Condition]::TrueCondition)
    $optionalParameters = @{}
    if ($PSBoundParameters.ContainsKey('RefusalSnapshot')) {
        $optionalParameters.RefusalSnapshot = $RefusalSnapshot
    }
    $resolving = $true
    return Resolve-CapAutomationCandidate -Candidates @($elements) -ExpectedProcessId $ExpectedProcessId `
        -Name $Name -AutomationId $AutomationId -AutomationIdPrefix $AutomationIdPrefix -AllowOffscreen:$AllowOffscreen `
        @optionalParameters -RefusalContext $(if ($script:CapTracePath) {
            @{ RootHandle = if ($PSCmdlet.ParameterSetName -eq 'Window') { $RootHandle } else { $null }
                ProcessIdentity = $ProcessIdentity; RootProcessId = $rootProcessId; Scope = $Scope; ParameterSet = $PSCmdlet.ParameterSetName }
        } else { $null })
    } catch {
        if (-not $resolving -and $script:CapTracePath) {
            $context = @{
                    RootHandle = if ($PSCmdlet.ParameterSetName -eq 'Window') { $RootHandle } else { $null }
                    ProcessIdentity = $ProcessIdentity; RootProcessId = $rootProcessId; Scope = $Scope; ParameterSet = $PSCmdlet.ParameterSetName }
            if ($null -ne $RefusalSnapshot) {
                $RefusalSnapshot.Value = @{ Candidates = $null; CandidatesObserved = $false; ExpectedProcessId = $ExpectedProcessId
                    Name = $Name; AutomationId = $AutomationId; AutomationIdPrefix = $AutomationIdPrefix
                    AllowOffscreen = $AllowOffscreen.IsPresent; Context = $context; EmissionAttempted = $false }
            } else {
                Write-CapSelectorRefusal -Candidates $null -CandidatesObserved $false -ExpectedProcessId $ExpectedProcessId `
                    -Name $Name -AutomationId $AutomationId -AutomationIdPrefix $AutomationIdPrefix `
                    -AllowOffscreen $AllowOffscreen.IsPresent -Refusal $_ -Context $context
            }
        }
        throw
    }
}

function Get-CapWireTargetBinding {
    param([Parameter(Mandatory)][string]$Repository,[Parameter(Mandatory)][string]$OwnedRoot)
    $sources=[ordered]@{}
    foreach ($file in @('GraphCanvas.zig','DesignTokens.zig','NativeForms.zig','SheetFramework.zig')) {
        $path=Join-Path $Repository "graphcode-windows\src\$file"
        $sources[$file]=[IO.File]::ReadAllText($path)
    }
    $canvas=$sources['GraphCanvas.zig']
    $unwired=[regex]::Match($canvas,'(?s)fn unwiredActionBoundsForZoom\(.*?\n\}')
    $numbers=@([regex]::Matches($unwired.Value,'scaledValue\((\d+), zoom\)') |
        ForEach-Object {[int]$_.Groups[1].Value})
    $width=[regex]::Match($sources['DesignTokens.zig'],'loop_card_width: i32 = (\d+);')
    $height=[regex]::Match($sources['DesignTokens.zig'],'loop_card_height: i32 = (\d+);')
    if (($numbers -join ',') -cne '11,31,84,51,90,31,176,51' -or
        $width.Groups[1].Value -cne '250' -or $height.Groups[1].Value -cne '96' -or
        $sources['NativeForms.zig'] -notmatch 'c\.WS_CHILD \| c\.WS_VISIBLE \| c\.WS_CLIPCHILDREN' -or
        $sources['NativeForms.zig'] -notmatch 'sheet\.viewport,' -or
        $sources['NativeForms.zig'] -notmatch 'const class_name = .*"GraphCodeNativeForm"' -or
        $sources['SheetFramework.zig'] -notmatch 'const host_class = .*"GraphCodeSheetHost"' -or
        $canvas -notmatch '(?s)fn connectorPositionForIndex\(.*?\.x = if \(outgoing\) bounds\.right else bounds\.left,.*?\.y = @divTrunc\(bounds\.top \+ bounds\.bottom, 2\),') {
        throw 'Wire target source geometry or sheet hierarchy changed; no guessed fallback.'
    }
    $project=Join-Path ([IO.Path]::GetFullPath($OwnedRoot).TrimEnd('\')) 'fixtures\wire-project'
    $source='60000000-0000-4000-8000-000000000001'
    $target='60000000-0000-4000-8000-000000000002'
    return [pscustomobject]@{
        schemaVersion=2L;scene='s-goal-unwired-unselected';phase='wire-completion'
        gesture='SOURCE_CONNECTOR_DRAG_DROP';sourceConnector='RIGHT_CENTRE'
        projectPath=$project;sourceNodeId=$source;targetNodeId=$target
        sourceCardId=(Get-CapMatchedAutomationId "project-card:$project`:$source")
        targetCardId=(Get-CapMatchedAutomationId "project-card:$project`:$target")
        wireIdentity="wire-node:$project`:$source"
        wireId=(Get-CapMatchedAutomationId "wire-node:$project`:$source")
        sourceName='Wire source';targetName='Wire target'
        cardWH=@(250,96)
        # The title band ends before the first source-defined inline action.
        safeLogicalBounds=@($numbers[0],0,$numbers[6],$numbers[1])
        sheetClass='GraphCodeSheetHost';contentClass='GraphCodeNativeForm'
        sourceHashes=[pscustomobject]([ordered]@{
            canvas=(Get-FileHash (Join-Path $Repository 'graphcode-windows\src\GraphCanvas.zig')).Hash
            tokens=(Get-FileHash (Join-Path $Repository 'graphcode-windows\src\DesignTokens.zig')).Hash
            forms=(Get-FileHash (Join-Path $Repository 'graphcode-windows\src\NativeForms.zig')).Hash
            sheets=(Get-FileHash (Join-Path $Repository 'graphcode-windows\src\SheetFramework.zig')).Hash
        })
    }
}

function Assert-CapWireTargetBinding {
    param([AllowNull()]$Binding,[Parameter(Mandatory)][string]$Repository,
        [Parameter(Mandatory)][string]$OwnedRoot)
    $expected=Get-CapWireTargetBinding -Repository $Repository -OwnedRoot $OwnedRoot
    if ($null -eq $Binding -or -not [Text.Json.Nodes.JsonNode]::DeepEquals(
        [Text.Json.Nodes.JsonNode]::Parse(($Binding|ConvertTo-Json -Depth 20 -Compress)),
        [Text.Json.Nodes.JsonNode]::Parse(($expected|ConvertTo-Json -Depth 20 -Compress)))) {
        throw 'Wire planned source/target binding differs or is missing.'
    }
    return $Binding
}

function Get-CapWireTargetObservation {
    param([Parameter(Mandatory)]$Binding,[Parameter(Mandatory)][object[]]$Rows,
        [Parameter(Mandatory)][int]$ExpectedProcessId,[Parameter(Mandatory)][uint32]$Dpi)
    $null=Assert-CapUiaProcessIds -ExpectedProcessId $ExpectedProcessId `
        -ObservedProcessIds @($Rows|ForEach-Object {[int]$_.ProcessId})
    $source=@($Rows|Where-Object AutomationId -CEQ $Binding.sourceCardId)
    $target=@($Rows|Where-Object AutomationId -CEQ $Binding.targetCardId)
    $wire=@($Rows|Where-Object AutomationId -CEQ $Binding.wireId)
    $status=@($Rows|Where-Object AutomationId -CEQ 'status')
    if ($source.Count -ne 1 -or $target.Count -ne 1 -or $wire.Count -ne 1 -or
        $source[0].Name -cne $Binding.sourceName -or $target[0].Name -cne $Binding.targetName -or
        $wire[0].Name -cne 'Wire it up' -or $status.Count -ne 1 -or
        $status[0].Name -cne 'Choose a target loop to wire this entry') {
        throw 'Wire source/target identity or active Wire mode differs.'
    }
    $scale=$Dpi/96.0
    foreach ($card in @($source[0],$target[0])) {
        $b=@($card.Bounds)
        if ($card.IsOffscreen -or -not $card.IsEnabled -or $b.Count -ne 4 -or
            @($b|Where-Object {-not [double]::IsFinite($_)}).Count -ne 0 -or
            [Math]::Abs(($b[2]-$b[0])-$Binding.cardWH[0]*$scale) -gt 1 -or
            [Math]::Abs(($b[3]-$b[1])-$Binding.cardWH[1]*$scale) -gt 1) {
            throw 'Wire card bounds/scale are stale or invalid.'
        }
    }
    $bounds=@($target[0].Bounds)
    $safe=@(
        ($bounds[0]+$Binding.safeLogicalBounds[0]*$scale),
        ($bounds[1]+$Binding.safeLogicalBounds[1]*$scale),
        ($bounds[0]+$Binding.safeLogicalBounds[2]*$scale),
        ($bounds[1]+$Binding.safeLogicalBounds[3]*$scale))
    $point=@([int][Math]::Floor(($safe[0]+$safe[2])/2),[int][Math]::Floor(($safe[1]+$safe[3])/2))
    if ($Binding.gesture -cne 'SOURCE_CONNECTOR_DRAG_DROP' -or $Binding.sourceConnector -cne 'RIGHT_CENTRE') {
        throw 'Unsupported wire gesture or source connector binding.'
    }
    $start=@([int][Math]::Floor($source[0].Bounds[2]),
        [int][Math]::Floor(($source[0].Bounds[1]+$source[0].Bounds[3])/2))
    foreach ($row in $Rows) {
        if ($row.AutomationId -ceq $Binding.targetCardId -or $row.AutomationId -cin @('graph','status')) {continue}
        $b=@($row.Bounds)
        if (-not $row.IsOffscreen -and $b.Count -eq 4 -and $point[0] -ge $b[0] -and
            $point[0] -lt $b[2] -and $point[1] -ge $b[1] -and $point[1] -lt $b[3]) {
            throw "Unsafe wire target point overlaps another card/control: $($row.AutomationId)"
        }
    }
    foreach ($row in $Rows) {
        if ($row.AutomationId -ceq $Binding.sourceCardId -or $row.AutomationId -cin @('graph','status')) {continue}
        $b=@($row.Bounds)
        if (-not $row.IsOffscreen -and $b.Count -eq 4 -and $start[0] -ge $b[0] -and
            $start[0] -lt $b[2] -and $start[1] -ge $b[1] -and $start[1] -lt $b[3]) {
            throw "Unsafe wire source connector overlaps another card/control: $($row.AutomationId)"
        }
    }
    if ($point[0] -le $bounds[0] -or $point[0] -ge $bounds[2] -or
        $point[1] -le $bounds[1] -or $point[1] -ge $bounds[3]) {throw 'Unsafe wire target point outside card.'}
    return [pscustomobject]@{binding=$Binding;source=$source[0];target=$target[0]
        mode=$status[0].Name;safeBounds=$safe;screenPoint=$point;sourceScreenPoint=$start;dpi=$Dpi}
}

function Get-UiaReadonlyEndpointsDecision($snapshot, [int] $processId, [long] $owner,
    [string] $title, [string] $from, [string] $to) {
    if ($null -eq $snapshot -or $processId -le 0 -or $owner -le 0 -or
        $snapshot.handle -le 0 -or $snapshot.processId -ne $processId -or $snapshot.owner -ne $owner -or
        $snapshot.class -cne 'GraphCodeSheetHost' -or $snapshot.title -cne $title -or
        $snapshot.captionless -ne $true -or [string]::IsNullOrWhiteSpace($from) -or
        [string]::IsNullOrWhiteSpace($to) -or $from -ieq $to) {return @{ready=$false}}
    foreach ($child in @(
        @{row=$snapshot.viewport;parent=$snapshot.handle;class='GraphCodeSheetViewport'},
        @{row=$snapshot.content;parent=$snapshot.viewport.handle;class='GraphCodeNativeForm'})) {
        $row=$child.row
        if ($null -eq $row -or $row.handle -le 0 -or $row.parent -ne $child.parent -or
            $row.processId -ne $processId -or $row.class -cne $child.class -or $row.matches -ne 1 -or
            $row.stable -ne $true -or $row.owned -ne $true -or
            [string]::IsNullOrWhiteSpace($row.runtime)) {return @{ready=$false}}
    }
    $fields=@($snapshot.fields)
    if ($fields.Count -ne 2) {return @{ready=$false}}
    for ($index=0;$index -lt 2;$index++) {
        $row=$fields[$index]
        $expected=@($from,$to)[$index]
        if ($null -eq $row -or $row.handle -le 0 -or $row.parent -ne $snapshot.content.handle -or
            $row.processId -ne $processId -or $row.semanticProcessId -ne $processId -or
            $row.controlId -ne (9100+$index) -or $row.class -cne 'Edit' -or $row.matches -ne 1 -or
            $row.stable -ne $true -or $row.owned -ne $true -or $row.readonly -ne $true -or
            -not $row.Contains('nativeReadonly') -or $row.nativeReadonly -ne $true -or
            [string]::IsNullOrWhiteSpace($row.runtime) -or $row.value -ine $expected -or
            $row.semanticValue -cne $row.value) {return @{ready=$false}}
    }
    if ($fields[0].handle -eq $fields[1].handle) {return @{ready=$false}}
    return @{ready=$true;source=$fields[0].value;target=$fields[1].value}
}

function Read-UiaReadonlyEdgeEndpoints {
    param(
        [Parameter(Mandatory)]$Dialog,
        [Parameter(Mandatory)][int]$ProcessId,
        [Parameter(Mandatory)][IntPtr]$Owner,
        [Parameter(Mandatory)][string]$Title,
        [string]$ExpectedSource='11111111-1111-4111-8111-111111111111',
        [string]$ExpectedTarget='22222222-2222-4222-8222-222222222222',
        [string]$AssemblyPath=$env:GRAPHCODE_VALIDATION_ASSEMBLY
    )
    if ([string]::IsNullOrWhiteSpace($AssemblyPath)) {
        $AssemblyPath=& (Join-Path $PSScriptRoot 'Build-CompiledValidationRunner.ps1')
    }
    foreach ($requiredType in @('GraphCodeUiaGateState','GraphCodeMultiProjectEditNative')) {
        & (Join-Path $PSScriptRoot 'Import-CompiledValidationAssembly.ps1') `
            -AssemblyPath $AssemblyPath -RequiredType $requiredType | Out-Null
    }
    $sheet=[IntPtr]::new([long]$Dialog.Current.NativeWindowHandle)
    $snapshot=@{
        handle=$sheet.ToInt64();processId=[GraphCodeUiaGateState]::WindowProcessId($sheet)
        owner=[GraphCodeUiaGateState]::WindowOwner($sheet).ToInt64()
        class=[GraphCodeUiaGateState]::WindowClass($sheet);title=[GraphCodeUiaGateState]::WindowTitle($sheet)
        captionless=[GraphCodeUiaGateState]::IsCaptionlessSheet($sheet)
    }
    if ($snapshot.processId -ne $ProcessId -or $snapshot.owner -ne $Owner.ToInt64() -or
        $snapshot.class -cne 'GraphCodeSheetHost' -or $snapshot.title -cne $Title -or -not $snapshot.captionless) {
        throw 'Readonly endpoint sheet identity changed before reads'
    }
    $raw=[Windows.Automation.TreeWalker]::RawViewWalker
    function Read-EndpointChild([IntPtr]$parent,[string]$class,[int]$id) {
        $handle=if ($id -eq 0) {[GraphCodeUiaGateState]::FindChild($parent,$class)}
            else {[GraphCodeUiaGateState]::ControlById($parent,$id)}
        if ($handle -eq [IntPtr]::Zero -or
            [GraphCodeUiaGateState]::WindowProcessId($handle) -ne $ProcessId -or
            [GraphCodeUiaGateState]::WindowClass($handle) -cne $class -or
            -not [GraphCodeUiaGateState]::IsControlOwnedBy($sheet,$handle,$id)) {
            throw 'Exact owned readonly endpoint child missing'
        }
        $element=[Windows.Automation.AutomationElement]::FromHandle($handle)
        $runtime=$element.GetRuntimeId() -join ','
        $sibling=$raw.GetFirstChild([Windows.Automation.AutomationElement]::FromHandle($parent))
        $visited=0;$matches=0
        while ($null -ne $sibling) {
            if ($visited -ge 256 -or $sibling.Current.ProcessId -ne $ProcessId) {
                throw 'Readonly endpoint children exceeded their owned bounded census'
            }
            $candidate=[IntPtr]::new([long]$sibling.Current.NativeWindowHandle)
            if ($candidate -ne [IntPtr]::Zero -and
                [GraphCodeUiaGateState]::WindowClass($candidate) -ceq $class -and
                [GraphCodeUiaGateState]::ControlIdOf($candidate) -eq $id) {$matches++}
            $visited++;$sibling=$raw.GetNextSibling($sibling)
        }
        $again=if ($id -eq 0) {[GraphCodeUiaGateState]::FindChild($parent,$class)}
            else {[GraphCodeUiaGateState]::ControlById($parent,$id)}
        $row=@{
            handle=$handle.ToInt64();parent=[long]$raw.GetParent($element).Current.NativeWindowHandle
            processId=[GraphCodeUiaGateState]::WindowProcessId($handle);semanticProcessId=$element.Current.ProcessId
            class=[GraphCodeUiaGateState]::WindowClass($handle);controlId=[GraphCodeUiaGateState]::ControlIdOf($handle)
            owned=[GraphCodeUiaGateState]::IsControlOwnedBy($sheet,$handle,$id)
            runtime=$runtime;matches=$matches;stable=($again -eq $handle -and ($element.GetRuntimeId() -join ',') -ceq $runtime)
        }
        if ($row.parent -ne $parent.ToInt64() -or $row.matches -ne 1 -or -not $row.stable) {
            throw 'Readonly endpoint child is duplicate, stale or not a direct owned descendant'
        }
        if ($id -ne 0) {
            $pattern=$element.GetCurrentPattern([Windows.Automation.ValuePattern]::Pattern)
            $row.readonly=$pattern.Current.IsReadOnly
            $row.nativeReadonly=[GraphCodeUiaGateState]::IsReadonlyEdit($handle)
            $row.semanticValue=$pattern.Current.Value
            $row.value=[GraphCodeMultiProjectEditNative]::Buffer($handle,100)
            $row.stable=$row.stable -and [GraphCodeUiaGateState]::ControlById($parent,$id) -eq $handle -and
                ($element.GetRuntimeId() -join ',') -ceq $runtime
        }
        return $row
    }
    $snapshot.viewport=Read-EndpointChild $sheet 'GraphCodeSheetViewport' 0
    $snapshot.content=Read-EndpointChild ([IntPtr]::new($snapshot.viewport.handle)) 'GraphCodeNativeForm' 0
    $content=[IntPtr]::new($snapshot.content.handle)
    $snapshot.fields=@((Read-EndpointChild $content 'Edit' 9100),(Read-EndpointChild $content 'Edit' 9101))
    $decision=Get-UiaReadonlyEndpointsDecision $snapshot $ProcessId $Owner.ToInt64() $Title $ExpectedSource $ExpectedTarget
    if (-not $decision.ready) {throw 'Readonly native/semantic endpoint identity or value changed'}
    Write-Host ('UIA_READONLY_ENDPOINT_EVIDENCE=' + ($snapshot|ConvertTo-Json -Depth 6 -Compress))
    return @{source=$decision.source;target=$decision.target;snapshot=$snapshot}
}

function Resolve-CapOwnedSheet {
    param([Parameter(Mandatory)][AllowEmptyCollection()][object[]]$Rows,
        [Parameter(Mandatory)][long]$RootHandle,[Parameter(Mandatory)][int]$ExpectedProcessId,
        [string]$SheetClass='GraphCodeSheetHost',[string]$ContentClass='GraphCodeNativeForm')
    $null=Assert-CapUiaProcessIds -ExpectedProcessId $ExpectedProcessId `
        -ObservedProcessIds @($Rows|ForEach-Object {[int]$_.ProcessId})
    $hosts=@($Rows|Where-Object {$_.ClassName -ceq $SheetClass -and $_.Owner -eq $RootHandle -and $_.Visible})
    if ($hosts.Count -eq 0) {return $null}
    if ($hosts.Count -ne 1) {throw 'Ambiguous owned sheet hosts.'}
    $hostRow=$hosts[0]
    $contents=@(foreach ($row in $Rows) {
        if ($row.ClassName -cne $ContentClass -or -not $row.Visible) {continue}
        $parent=[long]$row.Parent
        $seen=[Collections.Generic.HashSet[long]]::new()
        while ($parent -ne 0 -and $parent -ne $hostRow.Handle) {
            if (-not $seen.Add($parent)) {throw 'Cyclic sheet hierarchy.'}
            $parents=@($Rows|Where-Object Handle -EQ $parent)
            if ($parents.Count -ne 1) {throw 'Missing or ambiguous sheet ancestor.'}
            $parent=[long]$parents[0].Parent
        }
        if ($parent -eq $hostRow.Handle) {$row}
    })
    if ($contents.Count -eq 0) {return $null}
    if ($contents.Count -ne 1) {throw 'Missing or ambiguous owned sheet child content.'}
    return [pscustomobject]@{host=$hostRow;content=$contents[0]}
}

function Assert-CapWireTargetStable {
    param([Parameter(Mandatory)]$First,[Parameter(Mandatory)]$Second,
        [Parameter(Mandatory)][int[]]$RootBefore,[Parameter(Mandatory)][int[]]$RootAfter)
    if ($RootBefore.Count -eq 0 -or ($RootBefore -join ',') -cne ($RootAfter -join ',') -or
        ($First|ConvertTo-Json -Depth 20 -Compress) -cne ($Second|ConvertTo-Json -Depth 20 -Compress)) {
        throw 'Wire target element/root identity or bounds drifted before dispatch.'
    }
}

function Get-CapWireAlgorithmPreflight {
    param([Parameter(Mandatory)]$Binding,[Parameter(Mandatory)][int]$ExpectedProcessId)
    $rows=@(foreach ($spec in @(
        @($Binding.sourceCardId,$Binding.sourceName,@(0,0,250,96)),
        @($Binding.targetCardId,$Binding.targetName,@(300,0,550,96)),
        @($Binding.wireId,'Wire it up',@(11,31,84,51)),
        @('fixture-target-mark','Mark as entry',@(390,31,476,51)),
        @('status','Choose a target loop to wire this entry',@(0,150,500,180))
    )) {
        [pscustomobject]@{AutomationId=$spec[0];Name=$spec[1];Bounds=$spec[2]
            ProcessId=$ExpectedProcessId;IsEnabled=$true;IsOffscreen=$false}
    })
    $target=Get-CapWireTargetObservation -Binding $Binding -Rows $rows `
        -ExpectedProcessId $ExpectedProcessId -Dpi 96
    $sheetRows=@(
        [pscustomobject]@{Handle=2L;Owner=1L;Parent=0L;ProcessId=$ExpectedProcessId
            ClassName=$Binding.sheetClass;Visible=$true},
        [pscustomobject]@{Handle=3L;Owner=0L;Parent=2L;ProcessId=$ExpectedProcessId
            ClassName='fixture-viewport';Visible=$true},
        [pscustomobject]@{Handle=4L;Owner=0L;Parent=3L;ProcessId=$ExpectedProcessId
            ClassName=$Binding.contentClass;Visible=$true})
    $sheet=Resolve-CapOwnedSheet -Rows $sheetRows -RootHandle 1 -ExpectedProcessId $ExpectedProcessId
    if ($null -eq $sheet) {throw 'Wire algorithm fixture did not resolve owned sheet content.'}
    return [pscustomobject]@{kind='MODEL_FIXTURE_SHARED_PRODUCTION_ALGORITHMS_NOT_NATIVE_ACTION'
        target=$target;sheet=$sheet;runtimeWindowEvidence=$false;productLaunches=0;providerLaunches=0}
}

function Initialize-CapUiaClient {
    param([string]$AssemblyPath=$env:GRAPHCODE_VALIDATION_ASSEMBLY)
    if (-not $PSBoundParameters.ContainsKey('AssemblyPath') -and
        -not [Environment]::GetEnvironmentVariables('Process').Contains('GRAPHCODE_VALIDATION_ASSEMBLY')) {
        $AssemblyPath=Join-Path $PSScriptRoot 'ValidationRunner\bin\Release\net10.0-windows\ValidationRunner.dll'
    }
    if ([string]::IsNullOrWhiteSpace($AssemblyPath)) {
        throw 'Capture UIA client requires the explicit current compiled validation assembly.'
    }
    $assembly=& (Join-Path $PSScriptRoot 'Import-CompiledValidationAssembly.ps1') `
        -AssemblyPath $AssemblyPath -RequiredType 'GraphCodeUiaGateState'
    if ($assembly -isnot [Reflection.Assembly]) {
        throw 'Capture UIA client initialization did not return the validated assembly.'
    }
    Write-CapTrace -Command 'CaptureUiaClientInitialized' -Parameters @{
        assemblyPath=$assembly.Location;assemblyMvid=$assembly.ManifestModule.ModuleVersionId.ToString()
        providerPath=(Join-Path $PSHOME 'UIAutomationClientsideProviders.dll')
        validation='EXISTING_SOURCE_BOUND_SIGNED_RUNTIME_PROVIDER_LOADER'
        registration='EXISTING_MANAGED_IDEMPOTENT_REGISTRATION'}
}

function Get-CapOwnedWindowStructure {
    param([Parameter(Mandatory)][IntPtr]$RootHandle,[Parameter(Mandatory)]$ProcessIdentity)
    $null=Assert-CapRootProcess -RootHandle $RootHandle -ProcessIdentity $ProcessIdentity
    try {$rows=@([CapNative]::WindowStructure($RootHandle,$ProcessIdentity.Pid))}
    catch {
        $cause=$_.Exception
        while ($cause.InnerException) {$cause=$cause.InnerException}
        Write-CapTrace -Command 'OwnedWindowStructureFailure' -Parameters @{
            root=[long]$RootHandle;error=$cause.Message
            observedRows=($cause.Data['ObservedRows']|ConvertTo-Json -Depth 10 -Compress)
            ancestryChange=($cause.Data['WindowAncestryFailure']|ConvertTo-Json -Depth 3 -Compress)}
        throw
    }
    $null=Assert-CapRootProcess -RootHandle $RootHandle -ProcessIdentity $ProcessIdentity
    Write-CapTrace -Command $MyInvocation.MyCommand.Name -Parameters @{
        root=[long]$RootHandle;rows=($rows|ConvertTo-Json -Depth 10 -Compress)}
    return $rows
}

function Get-CapOwnedWindowHierarchy {
    param([Parameter(Mandatory)][IntPtr]$RootHandle,[Parameter(Mandatory)]$ProcessIdentity)
    $null=Assert-CapRootProcess -RootHandle $RootHandle -ProcessIdentity $ProcessIdentity
    try {$rows=@([CapNative]::WindowHierarchy($RootHandle,$ProcessIdentity.Pid))}
    catch {
        $cause=$_.Exception
        while ($cause.InnerException) {$cause=$cause.InnerException}
        Write-CapTrace -Command 'OwnedWindowCensusFailure' -Parameters @{
            root=[long]$RootHandle;error=$cause.Message
            observedRows=($cause.Data['ObservedRows']|ConvertTo-Json -Depth 10 -Compress)
            failedWindow=($cause.Data['WindowTextQueryFailure']|ConvertTo-Json -Depth 3 -Compress)
            ancestryChange=($cause.Data['WindowAncestryFailure']|ConvertTo-Json -Depth 3 -Compress)}
        throw
    }
    $null=Assert-CapRootProcess -RootHandle $RootHandle -ProcessIdentity $ProcessIdentity
    Write-CapTrace -Command $MyInvocation.MyCommand.Name -Parameters @{
        root=[long]$RootHandle;rows=($rows|ConvertTo-Json -Depth 10 -Compress)}
    return $rows
}

function Get-CapDirectChildren {
    [CmdletBinding()]
    param([Parameter(Mandatory)][System.Windows.Automation.AutomationElement]$Parent)
    Write-CapTrace -Command $MyInvocation.MyCommand.Name -Parameters $PSBoundParameters


    $children = $Parent.FindAll(
        [System.Windows.Automation.TreeScope]::Children,
        [System.Windows.Automation.Condition]::TrueCondition
    )
    return @($children)
}

function Get-CapActionObservations {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][object]$Parent,
        [Parameter(Mandatory)][ValidateRange(1, 2147483647)][int]$ExpectedProcessId,
        [Parameter(Mandatory)][string[]]$RequiredNames,
        [scriptblock]$ChildrenResolver
    )
    Write-CapTrace -Command $MyInvocation.MyCommand.Name -Parameters $PSBoundParameters


    $children = if ($ChildrenResolver) { @(& $ChildrenResolver $Parent) } else { @(Get-CapDirectChildren -Parent $Parent) }
    $observations = [Collections.Generic.List[object]]::new()
    foreach ($child in $children) {
        $current = if ($child.PSObject.Properties['Current']) { $child.Current } else { $child }
        $null = Assert-CapUiaProcessIds -ExpectedProcessId $ExpectedProcessId -ObservedProcessIds @([int]$current.ProcessId)
        if ($current.Name -notin $RequiredNames) { continue }
        $bounds = $current.BoundingRectangle
        if ($current.IsOffscreen -or $bounds.Width -le 0 -or $bounds.Height -le 0) {
            throw "Action observation '$($current.Name)' is not visibly bounded."
        }
        $observations.Add([pscustomobject]@{
            Name = [string]$current.Name
            AutomationId = [string]$current.AutomationId
            ProcessId = [int]$current.ProcessId
            IsEnabled = [bool]$current.IsEnabled
            Bounds = [pscustomobject]@{ Left = $bounds.Left; Top = $bounds.Top; Width = $bounds.Width; Height = $bounds.Height }
        })
    }
    foreach ($name in $RequiredNames) {
        $count = @($observations | Where-Object Name -CEQ $name).Count
        if ($count -ne 1) { throw "Expected one visible direct action observation '$name'; found=$count." }
    }
    return @($observations)
}

function Get-CapGraphActionObservations {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][IntPtr]$RootHandle,
        [Parameter(Mandatory)]$ProcessIdentity,
        [Parameter(Mandatory)][string[]]$RequiredNames,
        [scriptblock]$GraphResolver,
        [scriptblock]$ChildrenResolver,
        [scriptblock]$WindowProcessResolver
    )
    Write-CapTrace -Command $MyInvocation.MyCommand.Name -Parameters $PSBoundParameters


    if (($GraphResolver -or $ChildrenResolver -or $WindowProcessResolver) -and
        (-not $GraphResolver -or -not $ChildrenResolver -or -not $WindowProcessResolver)) {
        throw 'Graph/action observation mocks must supply all three resolver seams.'
    }
    $null = Assert-CapRootProcess -RootHandle $RootHandle -ProcessIdentity $ProcessIdentity `
        -WindowProcessResolver $WindowProcessResolver
    $graph = if ($GraphResolver) {
        & $GraphResolver $RootHandle $ProcessIdentity
    } else {
        Find-CapAutomationElement -RootHandle $RootHandle -ProcessIdentity $ProcessIdentity `
            -ExpectedProcessId $ProcessIdentity.Pid -Name 'Graph' -AutomationId 'graph'
    }
    if ($null -eq $graph) { throw 'The owned Graph UIA element is unavailable.' }
    $current = if ($graph.PSObject.Properties['Current']) { $graph.Current } else { $graph }
    $null = Assert-CapUiaProcessIds -ExpectedProcessId $ProcessIdentity.Pid -ObservedProcessIds @([int]$current.ProcessId)
    return Get-CapActionObservations -Parent $graph -ExpectedProcessId $ProcessIdentity.Pid `
        -RequiredNames $RequiredNames -ChildrenResolver $ChildrenResolver
}

function Assert-CapRootProcess {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][IntPtr]$RootHandle,
        [Parameter(Mandatory)]$ProcessIdentity,
        [scriptblock]$WindowProcessResolver
    )
    Write-CapTrace -Command $MyInvocation.MyCommand.Name -Parameters $PSBoundParameters


    $verified = Assert-CapProcessIdentity -Identity $ProcessIdentity
    if ($verified.State -ne 'Live') { throw "Root process PID $($ProcessIdentity.Pid) is no longer live." }
    $windowProcessId = if ($WindowProcessResolver) {
        [int](& $WindowProcessResolver $RootHandle)
    } else {
        [CapNative]::WindowProcessId($RootHandle)
    }
    if ($windowProcessId -ne [int]$ProcessIdentity.Pid) {
        throw "Root HWND belongs to PID $windowProcessId, not held generation PID $($ProcessIdentity.Pid)."
    }
    return $verified
}

function Invoke-CapAction {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$Action,
        [Parameter(Mandatory)][IntPtr]$RootHandle,
        [Parameter(Mandatory)]$ProcessIdentity,
        [string]$Name,
        [string]$SubjectId,
        [scriptblock]$Invoker,
        [scriptblock]$WindowProcessResolver,
        [scriptblock]$ElementResolver,
        [DateTime]$DeadlineUtc,
        [scriptblock]$BeforeElementPoll
    )
    Write-CapTrace -Command $MyInvocation.MyCommand.Name -Parameters $PSBoundParameters


    if ($Action -in @('reply', 'reclaim', 'keep')) { throw "Mutating graph action '$Action' is prohibited by the capture contract." }
    if ($Action -notin @('actual-size', 'open-project', 'overview-destination', 'open-loop', 'file-exit',
        'quick-chats-destination','open-quick-chat','workspace-show-graph','workspace-toggle-panel',
        'workspace-restart-session','workspace-new-tab','workspace-split-right','workspace-split-down',
        'workspace-select-tab','workspace-close-tab',
        'wire-node','mark-entry','attention-action')) {
        throw "Unsupported capture action '$Action'."
    }
    if ($WindowProcessResolver -and -not $Invoker) { throw 'A custom HWND resolver is allowed only with the action mock.' }
    if ($ElementResolver -and -not $Invoker) { throw 'A custom UIA candidate resolver is allowed only with the action mock.' }
    if ($Invoker -and $Action -notin @('file-exit') -and -not $ElementResolver) {
        throw 'UIA action mocks must exercise the production candidate resolver.'
    }
    $null = Assert-CapRootProcess -RootHandle $RootHandle -ProcessIdentity $ProcessIdentity -WindowProcessResolver $WindowProcessResolver
    $spec = Get-CapActionSpec -Action $Action -Name $Name -SubjectId $SubjectId
    if ($Action -eq 'file-exit') {
        if ($Invoker) { return & $Invoker $spec }
        $null = Assert-CapRootProcess -RootHandle $RootHandle -ProcessIdentity $ProcessIdentity -WindowProcessResolver $WindowProcessResolver
        if (-not [CapUiaGateState]::PostCommand($RootHandle, [uint32]$spec.CommandId)) {
            throw 'Posting the native File > Exit command failed.'
        }
        return [pscustomobject]@{ Action = $Action; CommandId = $spec.CommandId; Invoked = $true }
    }
    $element = if ($ElementResolver) {
        $candidates = @(& $ElementResolver $RootHandle $ProcessIdentity $spec)
        Resolve-CapAutomationCandidate -Candidates $candidates -ExpectedProcessId $ProcessIdentity.Pid `
            -Name $spec.Name -AutomationId $spec.AutomationId -AutomationIdPrefix $spec.AutomationIdPrefix
    } elseif ($PSBoundParameters.ContainsKey('DeadlineUtc')) {
        Wait-CapAutomationElement -Window $RootHandle -ProcessIdentity $ProcessIdentity `
            -Name $spec.Name -AutomationId $spec.AutomationId -AutomationIdPrefix $spec.AutomationIdPrefix `
            -DeadlineUtc $DeadlineUtc -BeforePoll $BeforeElementPoll -FindElement {
                param([ref]$Snapshot)
                Find-CapAutomationElement -RootHandle $RootHandle -ProcessIdentity $ProcessIdentity `
                    -ExpectedProcessId $ProcessIdentity.Pid -Name $spec.Name -AutomationId $spec.AutomationId `
                    -AutomationIdPrefix $spec.AutomationIdPrefix -RefusalSnapshot $Snapshot
            }
    } else {
        Find-CapAutomationElement -RootHandle $RootHandle -ProcessIdentity $ProcessIdentity `
            -ExpectedProcessId $ProcessIdentity.Pid -Name $spec.Name -AutomationId $spec.AutomationId `
            -AutomationIdPrefix $spec.AutomationIdPrefix
    }
    $current = if ($element.PSObject.Properties['Current']) { $element.Current } else { $element }
    $null = Assert-CapRootProcess -RootHandle $RootHandle -ProcessIdentity $ProcessIdentity -WindowProcessResolver $WindowProcessResolver
    $null = Assert-CapUiaProcessIds -ExpectedProcessId $ProcessIdentity.Pid -ObservedProcessIds @([int]$current.ProcessId)
    if ($Action -in @('quick-chats-destination','open-quick-chat','workspace-show-graph','workspace-toggle-panel',
        'workspace-restart-session','workspace-new-tab','workspace-split-right','workspace-split-down',
        'workspace-select-tab','workspace-close-tab',
        'wire-node','mark-entry','attention-action')) {
        if (-not $current.IsEnabled) { throw 'D action target is disabled.' }
        if ($current.ControlType -ne [System.Windows.Automation.ControlType]::Button -and
            $current.ControlType -ne [System.Windows.Automation.ControlType]::ListItem) { throw 'D action target has an unexpected control type.' }
        if ($Invoker -and (-not $element.PSObject.Properties['HasInvokePattern'] -or -not $element.HasInvokePattern)) {
            throw 'D component action target does not support InvokePattern.'
        }
        if ($Action -ceq 'workspace-toggle-panel' -and $SubjectId -cne 'AAAAAAAA-AAAA-4AAA-8AAA-AAAAAAAAAAAA') {
            throw 'D panel action requires the normal-loop subject.'
        }
    }
    if ($Invoker) { return & $Invoker $spec $element }
    $invoke = $element.GetCurrentPattern([System.Windows.Automation.InvokePattern]::Pattern)
    $invoke.Invoke()
    return [pscustomobject]@{
        Action = $Action
        Name = $spec.Name
        AutomationId = $element.Current.AutomationId
        Invoked = $true
    }
}

function Get-CapLogicalZoomEvidence {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][ValidateRange(0.01, 100000)][double]$PhysicalWidth,
        [Parameter(Mandatory)][ValidateRange(1, 1000)][int]$NaturalLogicalWidth,
        [Parameter(Mandatory)][ValidateRange(1, 960)][uint32]$Dpi
    )
    Write-CapTrace -Command $MyInvocation.MyCommand.Name -Parameters $PSBoundParameters

    $logicalWidth = $PhysicalWidth * 96.0 / $Dpi
    $percent = [Math]::Round(($logicalWidth / $NaturalLogicalWidth) * 100, 2)
    if ($percent -lt 99 -or $percent -gt 101) {
        throw "Actual-size logical zoom measured $percent%, expected 100%."
    }
    return [pscustomobject]@{
        NaturalLogicalWidth = $NaturalLogicalWidth
        MeasuredPhysicalWidth = $PhysicalWidth
        MeasuredLogicalWidth = [Math]::Round($logicalWidth, 4)
        Dpi = [long]$Dpi
        DpiBase = 96L
        ZoomPercent = $percent
    }
}

function Get-CapPrimaryPhysicalWorkArea {
    [CmdletBinding()]
    param()
    Write-CapTrace -Command $MyInvocation.MyCommand.Name -Parameters $PSBoundParameters

    $bounds = @([CapNative]::PrimaryPhysicalWorkArea())
    if ($bounds.Count -ne 4 -or $bounds[2] -le $bounds[0] -or $bounds[3] -le $bounds[1]) {
        throw 'Primary monitor physical work-area query returned invalid bounds.'
    }
    return [Drawing.Rectangle]::FromLTRB($bounds[0],$bounds[1],$bounds[2],$bounds[3])
}

function Measure-CapZoom {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][System.Windows.Automation.AutomationElement]$Element,
        [Parameter(Mandatory)][ValidateRange(1, 1000)][int]$NaturalWidth,
        [ValidateRange(1, 960)][uint32]$Dpi = 96
    )
    Write-CapTrace -Command $MyInvocation.MyCommand.Name -Parameters $PSBoundParameters


    $current = $Element.Current
    $rect = $current.BoundingRectangle
    if ($current.IsOffscreen -or $rect.Width -le 0 -or $rect.Height -le 0) {
        throw "Zoom probe '$($current.Name)' is not visibly bounded."
    }
    $logical = Get-CapLogicalZoomEvidence -PhysicalWidth $rect.Width `
        -NaturalLogicalWidth $NaturalWidth -Dpi $Dpi
    return [pscustomobject]@{
        Name = $current.Name
        AutomationId = $current.AutomationId
        Bounds = [pscustomobject]@{ Left = $rect.Left; Top = $rect.Top; Width = $rect.Width; Height = $rect.Height }
        NaturalWidth = $NaturalWidth
        MeasuredWidth = $rect.Width
        MeasuredLogicalWidth = $logical.MeasuredLogicalWidth
        Dpi = $logical.Dpi
        DpiBase = $logical.DpiBase
        ZoomPercent = $logical.ZoomPercent
    }
}

function Get-CapGraphCodeWindowIdentity {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$SourceText,
        [Parameter(Mandatory)][ValidatePattern('^[a-f0-9]{40}$')][string]$SourceCommit,
        [Parameter(Mandatory)][ValidateRange(1, 960)][uint32]$ExpectedDpi,
        [Parameter(Mandatory)][int[]]$LogicalClientWH
    )
    Write-CapTrace -Command $MyInvocation.MyCommand.Name -Parameters $PSBoundParameters

    if ($LogicalClientWH.Count -ne 2 -or $LogicalClientWH[0] -le 0 -or $LogicalClientWH[1] -le 0) {
        throw 'GraphCode source window identity requires two positive logical client dimensions.'
    }
    $pattern = '(?s)self\.hwnd\s*=\s*c\.CreateWindowExW\(\s*0,\s*class_name\.ptr,\s*title,\s*' +
        'c\.WS_OVERLAPPEDWINDOW\s*\|\s*c\.WS_CLIPCHILDREN,\s*c\.CW_USEDEFAULT,\s*c\.CW_USEDEFAULT,\s*' +
        '(?<width>[0-9]+),\s*(?<height>[0-9]+),\s*null,\s*null,\s*self\.instance,\s*@ptrCast\(self\),\s*' +
        '\)\s*orelse return error\.WindowCreationFailed;.*?try installMenu\(self\.hwnd\);.*?' +
        '_ = c\.ShowWindow\(self\.hwnd, c\.SW_SHOW\);'
    $matches = [regex]::Matches($SourceText, $pattern, [Text.RegularExpressions.RegexOptions]::CultureInvariant)
    if ($matches.Count -ne 1) {
        throw "GraphCode MainWindow source identity is missing or ambiguous at $SourceCommit."
    }
    $requestedOuterWH = @(
        [int]::Parse($matches[0].Groups['width'].Value, [Globalization.CultureInfo]::InvariantCulture),
        [int]::Parse($matches[0].Groups['height'].Value, [Globalization.CultureInfo]::InvariantCulture)
    )
    if ($requestedOuterWH[0] -le 0 -or $requestedOuterWH[1] -le 0) {
        throw 'GraphCode MainWindow source requested invalid outer dimensions.'
    }

    $windowStyleForAdjustment = 0x02CF0000L
    $windowExStyleForAdjustment = 0x00000000L
    $expectedRuntimeWindowStyle = 0x16CF0000L
    $expectedRuntimeWindowExStyle = 0x00000100L
    $hasMenu = $true
    $unit = [CapNative]::AdjustWindowRectForDpi(
        1, 1, $windowStyleForAdjustment, $hasMenu, $windowExStyleForAdjustment, $ExpectedDpi)
    $nonClientWH = @(([long]$unit[4] - 1L), ([long]$unit[5] - 1L))
    $initialClientWH = @(
        ([long]$requestedOuterWH[0] - $nonClientWH[0]),
        ([long]$requestedOuterWH[1] - $nonClientWH[1])
    )
    if ($initialClientWH[0] -le 0 -or $initialClientWH[1] -le 0) {
        throw 'GraphCode MainWindow source outer dimensions cannot contain the DPI-aware nonclient frame.'
    }
    $physicalClientWH = [Collections.Generic.List[long]]::new()
    foreach ($logical in $LogicalClientWH) {
        $scaled = [long]$logical * [long]$ExpectedDpi
        if ($scaled % 96L -ne 0) {
            throw "GraphCode source logical dimension $logical is not integral at DPI $ExpectedDpi."
        }
        $physicalClientWH.Add($scaled / 96L)
    }
    $adjusted = [CapNative]::AdjustWindowRectForDpi(
        [int]$physicalClientWH[0], [int]$physicalClientWH[1], $windowStyleForAdjustment,
        $hasMenu, $windowExStyleForAdjustment, $ExpectedDpi)
    return [pscustomobject][ordered]@{
        sourceContract = 'GRAPHCODE_MAIN_WINDOW_V1'
        sourceCommit = $SourceCommit
        expectedWindowDpi = [long]$ExpectedDpi
        requestedOuterWH = @([long]$requestedOuterWH[0], [long]$requestedOuterWH[1])
        expectedInitialClientWH = @($initialClientWH)
        expectedInitialOuterWH = @([long]$requestedOuterWH[0], [long]$requestedOuterWH[1])
        expectedPhysicalClientWH = @($physicalClientWH)
        expectedAdjustedOuterWH = @([long]$adjusted[4], [long]$adjusted[5])
        windowStyleForAdjustment = $windowStyleForAdjustment
        windowExStyleForAdjustment = $windowExStyleForAdjustment
        expectedRuntimeWindowStyle = $expectedRuntimeWindowStyle
        expectedRuntimeWindowExStyle = $expectedRuntimeWindowExStyle
        hasMenu = $hasMenu
        geometryDerivation = 'SOURCE_CREATEWINDOWEX_PLUS_WIN32_NORMALIZATION'
    }
}

function Assert-CapDpiWindowIdentity {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]$Metrics,
        [Parameter(Mandatory)]$Identity,
        [switch]$Initial,
        [int[]]$ExpectedOuterBounds = @()
    )
    Write-CapTrace -Command $MyInvocation.MyCommand.Name -Parameters $PSBoundParameters

    if ($Metrics -is [CapWindowSnapshot]) {
        $Metrics = [pscustomobject][ordered]@{
            OuterBounds = if ($null -eq $Metrics.OuterBounds) {
                $null
            } else {
                [long[]]@($Metrics.OuterBounds | ForEach-Object { [long]$_ })
            }
            ClientBounds = if ($null -eq $Metrics.ClientBounds) {
                $null
            } else {
                [long[]]@($Metrics.ClientBounds | ForEach-Object { [long]$_ })
            }
            Dpi = [long]$Metrics.Dpi
            Style = [long]$Metrics.Style
            ExStyle = [long]$Metrics.ExStyle
            HasMenu = [bool]$Metrics.HasMenu
        }
    }
    Assert-CapDataRecord $Metrics @{
        OuterBounds=[array];ClientBounds=[array];Dpi=[long];Style=[long];ExStyle=[long];HasMenu=[bool]
    } 'DPI-parametric window metrics'
    Assert-CapDataRecord $Identity @{
        sourceContract=[string];sourceCommit=[string];expectedWindowDpi=[long];requestedOuterWH=[array]
        expectedInitialClientWH=[array];expectedInitialOuterWH=[array]
        expectedPhysicalClientWH=[array];expectedAdjustedOuterWH=[array]
        windowStyleForAdjustment=[long];windowExStyleForAdjustment=[long];expectedRuntimeWindowStyle=[long]
        expectedRuntimeWindowExStyle=[long];hasMenu=[bool];geometryDerivation=[string]
    } 'DPI-parametric source window identity'
    if ($Metrics.Dpi -ne $Identity.expectedWindowDpi -or
        $Metrics.Style -ne $Identity.expectedRuntimeWindowStyle -or
        $Metrics.ExStyle -ne $Identity.expectedRuntimeWindowExStyle -or
        $Metrics.HasMenu -ne $Identity.hasMenu) {
        throw "DPI-parametric window identity differs: $(ConvertTo-Json $Metrics -Compress)."
    }
    if ($Metrics.OuterBounds.Count -ne 4 -or $Metrics.ClientBounds.Count -ne 4) {
        throw 'DPI-parametric window identity differs: geometry arrays are invalid.'
    }
    $outerWH = @(
        ([long]$Metrics.OuterBounds[2] - [long]$Metrics.OuterBounds[0]),
        ([long]$Metrics.OuterBounds[3] - [long]$Metrics.OuterBounds[1])
    )
    $clientWH = @(
        ([long]$Metrics.ClientBounds[2] - [long]$Metrics.ClientBounds[0]),
        ([long]$Metrics.ClientBounds[3] - [long]$Metrics.ClientBounds[1])
    )
    if ($Initial) {
        if (($outerWH -join ',') -cne ($Identity.expectedInitialOuterWH -join ',') -or
            ($clientWH -join ',') -cne ($Identity.expectedInitialClientWH -join ',') -or
            $Metrics.ClientBounds[0] -ne 0 -or $Metrics.ClientBounds[1] -ne 0) {
            throw "DPI-parametric physical initial geometry differs: $(ConvertTo-Json $Metrics -Compress)."
        }
    } else {
        if ($ExpectedOuterBounds.Count -ne 4 -or
            ($Metrics.OuterBounds -join ',') -cne ($ExpectedOuterBounds -join ',') -or
            ($clientWH -join ',') -cne ($Identity.expectedPhysicalClientWH -join ',') -or
            $Metrics.ClientBounds[0] -ne 0 -or $Metrics.ClientBounds[1] -ne 0) {
            throw "DPI-parametric positioned window identity differs: $(ConvertTo-Json $Metrics -Compress)."
        }
    }
    return $Metrics
}

function Get-CapDpiGeometry {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][int[]]$LogicalClientWH,
        [Parameter(Mandatory)][ValidateRange(1, 960)][uint32]$ExpectedDpi,
        [Parameter(Mandatory)][long]$WindowStyle,
        [Parameter(Mandatory)][long]$WindowExStyle,
        [Parameter(Mandatory)][bool]$HasMenu,
        [Parameter(Mandatory)][int[]]$WorkArea,
        [int[]]$ExpectedAdjustedOuterWH = @()
    )
    Write-CapTrace -Command $MyInvocation.MyCommand.Name -Parameters $PSBoundParameters

    if ($LogicalClientWH.Count -ne 2 -or $LogicalClientWH[0] -le 0 -or $LogicalClientWH[1] -le 0) {
        throw 'DPI-parametric geometry requires two positive logical client dimensions.'
    }
    if ($WorkArea.Count -ne 4 -or $WorkArea[2] -le $WorkArea[0] -or $WorkArea[3] -le $WorkArea[1]) {
        throw 'DPI-parametric geometry requires positive physical work-area bounds.'
    }
    $physical = [Collections.Generic.List[int]]::new()
    foreach ($logical in $LogicalClientWH) {
        $scaled = [long]$logical * [long]$ExpectedDpi
        if ($scaled % 96L -ne 0) {
            throw "DPI-parametric logical dimension $logical is not integral at DPI $ExpectedDpi."
        }
        $value = $scaled / 96L
        if ($value -le 0 -or $value -gt [int]::MaxValue) {
            throw 'DPI-parametric physical client dimension overflowed.'
        }
        $physical.Add([int]$value)
    }
    $adjusted = [CapNative]::AdjustWindowRectForDpi(
        $physical[0], $physical[1], $WindowStyle, $HasMenu, $WindowExStyle, $ExpectedDpi)
    $outerWH = @([int]$adjusted[4], [int]$adjusted[5])
    if ($ExpectedAdjustedOuterWH.Count -gt 0 -and
        ($ExpectedAdjustedOuterWH.Count -ne 2 -or
            ($ExpectedAdjustedOuterWH -join ',') -cne ($outerWH -join ','))) {
        throw "DPI-parametric adjusted outer size differs: $($outerWH -join 'x')."
    }
    $workWidth = $WorkArea[2] - $WorkArea[0]
    $workHeight = $WorkArea[3] - $WorkArea[1]
    if ($outerWH[0] -gt $workWidth -or $outerWH[1] -gt $workHeight) {
        throw "DPI-parametric window does not fit physical work area: outer=$($outerWH -join 'x') work=${workWidth}x${workHeight}."
    }
    return [pscustomobject]@{
        GeometrySchemaVersion = 2L
        GeometryDerivation = 'AdjustWindowRectExForDpi'
        LogicalClientWH = @([long]$LogicalClientWH[0], [long]$LogicalClientWH[1])
        PhysicalClientWH = @([long]$physical[0], [long]$physical[1])
        AdjustedOffsets = @([long]$adjusted[0], [long]$adjusted[1],
            [long]$adjusted[2], [long]$adjusted[3])
        NonClientWH = @([long]($outerWH[0] - $physical[0]), [long]($outerWH[1] - $physical[1]))
        OuterWH = @([long]$outerWH[0], [long]$outerWH[1])
        OuterBounds = @([long]$WorkArea[0], [long]$WorkArea[1],
            [long]($WorkArea[0] + $outerWH[0]), [long]($WorkArea[1] + $outerWH[1]))
        PhysicalWorkAreaBounds = @([long]$WorkArea[0], [long]$WorkArea[1],
            [long]$WorkArea[2], [long]$WorkArea[3])
        ActualDpi = [long]$ExpectedDpi
        DpiBase = 96L
        DpiScaleNumerator = [long]$ExpectedDpi
        DpiScaleDenominator = 96L
        WindowStyle = [long]$WindowStyle
        WindowExStyle = [long]$WindowExStyle
        HasMenu = $HasMenu
        Placement = 'MEASURED_FIT_WORKAREA'
        Resampled = $false
    }
}

function Assert-CapMatchedDpiImage {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]$Image,
        [Parameter(Mandatory)]$Contract,
        [Parameter()][string]$ExpectedEvidenceClassification = 'C8R_RDP_DPI192_QUALIFIED'
    )
    Write-CapTrace -Command $MyInvocation.MyCommand.Name -Parameters $PSBoundParameters

    Assert-CapDataRecord $Image @{
        evidenceClassification=[string];geometrySchemaVersion=[long];geometryDerivation=[string]
        logicalClientWH=[array];physicalClientBounds=[array];physicalOuterBounds=[array]
        nonClientWH=[array];rawPixelWH=[array];actualWindowDpi=[long];dpiBase=[long]
        dpiScaleNumerator=[long];dpiScaleDenominator=[long];windowStyle=[long]
        windowStyleForAdjustment=[long];windowExStyleForAdjustment=[long]
        windowExStyle=[long];hasMenu=[bool];physicalWorkAreaBounds=[array]
        placement=[string];resampled=[bool];clientBounds=[array];outerBounds=[array]
        width=[long];height=[long];dpi=[long];phase=[string]
    } 'DPI-parametric matched image'
    if ($Image.phase -cnotin @('before','after')) {
        throw 'DPI-parametric matched image phase identity differs.'
    }
    $identity = $Contract.windowIdentities.($Image.phase)
    if ($Image.evidenceClassification -cne $ExpectedEvidenceClassification -or
        $Image.geometrySchemaVersion -ne 3 -or $Image.geometryDerivation -cne 'AdjustWindowRectExForDpi' -or
        ($Image.logicalClientWH -join ',') -cne ($Contract.logicalClientWH -join ',') -or
        ($Image.physicalClientBounds -join ',') -cne
            "0,0,$($identity.expectedPhysicalClientWH[0]),$($identity.expectedPhysicalClientWH[1])" -or
        ($Image.clientBounds -join ',') -cne ($Image.physicalClientBounds -join ',') -or
        ($Image.physicalOuterBounds -join ',') -cne ($Image.outerBounds -join ',') -or
        ($Image.outerBounds[2]-$Image.outerBounds[0]) -ne $identity.expectedAdjustedOuterWH[0] -or
        ($Image.outerBounds[3]-$Image.outerBounds[1]) -ne $identity.expectedAdjustedOuterWH[1] -or
        ($Image.nonClientWH -join ',') -cne
            "$($identity.expectedAdjustedOuterWH[0]-$identity.expectedPhysicalClientWH[0]),$($identity.expectedAdjustedOuterWH[1]-$identity.expectedPhysicalClientWH[1])" -or
        ($Image.rawPixelWH -join ',') -cne ($identity.expectedAdjustedOuterWH -join ',') -or
        ($Image.rawPixelWH -join ',') -cne "$($Image.width),$($Image.height)" -or
        $Image.width -ne $identity.expectedAdjustedOuterWH[0] -or
        $Image.height -ne $identity.expectedAdjustedOuterWH[1] -or
        $Image.width -ne ($Image.outerBounds[2]-$Image.outerBounds[0]) -or
        $Image.height -ne ($Image.outerBounds[3]-$Image.outerBounds[1]) -or
        $Image.actualWindowDpi -ne $Contract.expectedWindowDpi -or
        $Image.dpi -ne $Contract.expectedWindowDpi -or $Image.dpiBase -ne $Contract.dpiBase -or
        $Image.dpiScaleNumerator -ne $Contract.expectedWindowDpi -or
        $Image.dpiScaleDenominator -ne $Contract.dpiBase -or
        $Image.windowStyle -ne $identity.expectedRuntimeWindowStyle -or
        $Image.windowStyleForAdjustment -ne $identity.windowStyleForAdjustment -or
        $Image.windowExStyleForAdjustment -ne $identity.windowExStyleForAdjustment -or
        $Image.windowExStyle -ne $identity.expectedRuntimeWindowExStyle -or
        $Image.hasMenu -ne $identity.hasMenu -or
        $Image.physicalWorkAreaBounds.Count -ne 4 -or
        ($Image.physicalWorkAreaBounds[2]-$Image.physicalWorkAreaBounds[0]) -lt
            $Contract.minimumPhysicalWorkAreaWH[0] -or
        ($Image.physicalWorkAreaBounds[3]-$Image.physicalWorkAreaBounds[1]) -lt
            $Contract.minimumPhysicalWorkAreaWH[1] -or
        $Image.placement -cne $Contract.placement -or $Image.resampled -cne $false) {
        throw 'DPI-parametric matched image logical, physical or raw-pixel metadata differs.'
    }
    return [pscustomobject]@{
        logicalClientWH=@($Image.logicalClientWH)
        physicalClientWH=@($identity.expectedPhysicalClientWH)
        outerWH=@([long]$Image.width,[long]$Image.height)
        dpi=[long]$Image.actualWindowDpi
        resampled=$false
        evidenceClassification=$Image.evidenceClassification
    }
}

function Get-CapWindowMetrics {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][IntPtr]$Window,
        [Parameter(Mandatory)]$ProcessIdentity
    )
    Write-CapTrace -Command $MyInvocation.MyCommand.Name -Parameters $PSBoundParameters


    $null = Assert-CapRootProcess -RootHandle $Window -ProcessIdentity $ProcessIdentity
    return [CapNative]::WindowSnapshot($Window, [int]$ProcessIdentity.Pid)
}

function Set-CapWindowPosition {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][IntPtr]$Window,
        [Parameter(Mandatory)]$ProcessIdentity,
        [int]$X = 30,
        [int]$Y = 30,
        [int]$Width = 1456,
        [int]$Height = 959
    )
    Write-CapTrace -Command $MyInvocation.MyCommand.Name -Parameters $PSBoundParameters


    $null = Assert-CapRootProcess -RootHandle $Window -ProcessIdentity $ProcessIdentity
    if (-not [CapNative]::SetWindowPosition($Window, $X, $Y, $Width, $Height)) {
        throw "SetWindowPos failed: $([Runtime.InteropServices.Marshal]::GetLastWin32Error())"
    }
}

function Find-CapTopLevelWindow {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]$ProcessIdentity,
        [ValidateSet('GraphCodeWindowsShell')][string]$ClassName = 'GraphCodeWindowsShell',
        [ValidateRange(1, 120)][int]$TimeoutSeconds = 30,
        [DateTime]$DeadlineUtc = [DateTime]::MaxValue
    )
    Write-CapTrace -Command $MyInvocation.MyCommand.Name -Parameters $PSBoundParameters


    $stopwatch = [Diagnostics.Stopwatch]::StartNew()
    while ($stopwatch.Elapsed.TotalSeconds -lt $TimeoutSeconds -and [DateTime]::UtcNow -lt $DeadlineUtc) {
        $verified = Assert-CapProcessIdentity -Identity $ProcessIdentity
        if ($verified.State -ne 'Live') { throw "Owned app PID $($ProcessIdentity.Pid) exited before its window appeared." }
        $window = [CapUiaGateState]::FindTopLevel($ClassName, [uint32]$ProcessIdentity.Pid)
        if ($window -ne [IntPtr]::Zero) {
            $null = Assert-CapRootProcess -RootHandle $window -ProcessIdentity $ProcessIdentity
            return $window
        }
        Start-Sleep -Milliseconds 100
    }
    throw "Owned window '$ClassName' did not appear within its remaining bounded wait."
}

function Capture-CapWindow {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][IntPtr]$Window,
        [Parameter(Mandatory)]$ProcessIdentity,
        [Parameter(Mandatory)][string]$Path
    )
    Write-CapTrace -Command $MyInvocation.MyCommand.Name -Parameters $PSBoundParameters


    $parent = Split-Path -Parent $Path
    if (-not (Test-Path -LiteralPath $parent -PathType Container)) { throw "Capture directory missing: $parent" }
    $null = Assert-CapRootProcess -RootHandle $Window -ProcessIdentity $ProcessIdentity
    $result = [CapNative]::CaptureWindow($Window, [int]$ProcessIdentity.Pid, $Path)
    return [pscustomobject]@{
        Path = $Path
        Width = $result.Width
        Height = $result.Height
        SampledColors = $result.SampledColors
        NonMagentaSamples = $result.NonMagentaSamples
        Dpi = $result.Dpi
        Sha256 = (Get-FileHash -Algorithm SHA256 -LiteralPath $Path).Hash
    }
}

function ConvertTo-CapImagePath {
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$Path)
    Write-CapTrace -Command $MyInvocation.MyCommand.Name -Parameters $PSBoundParameters


    $value = $Path.Trim()
    if ($value.StartsWith('\\?\UNC\', [StringComparison]::OrdinalIgnoreCase)) {
        $value = '\\' + $value.Substring(8)
    } elseif ($value.StartsWith('\\?\', [StringComparison]::OrdinalIgnoreCase) -or
        $value.StartsWith('\??\', [StringComparison]::OrdinalIgnoreCase)) {
        $value = $value.Substring(4)
    }
    return [IO.Path]::GetFullPath($value)
}

function Read-CapProcessAccess {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][Diagnostics.Process]$Process,
        [Parameter(Mandatory)][string]$Role,
        [Parameter(Mandatory)][string]$CallSite,
        [Nullable[int]]$ExpectedPid = $null
    )
    $handle = $null
    $processId = $null
    $handleState = $null
    $idState = $null
    $failures = [Collections.Generic.List[Exception]]::new()
    # Explicit accessors preserve failures that PowerShell's adapted properties
    # otherwise turn into null before the native method binder sees them.
    try { $handle = $Process.get_Handle() }
    catch [Management.Automation.MethodInvocationException], [InvalidOperationException], [ComponentModel.Win32Exception] {
        $handleState = 'GetterException'
        $failures.Add($_.Exception)
    }
    try { $processId = $Process.get_Id() }
    catch [Management.Automation.MethodInvocationException], [InvalidOperationException], [ComponentModel.Win32Exception] {
        $idState = 'GetterException'
        $failures.Add($_.Exception)
    }
    if ($null -eq $handleState) {
        $handleState = if ($null -eq $handle) { 'Null' }
            elseif ($handle -isnot [IntPtr] -or $handle -eq [IntPtr]::Zero -or $handle -eq [IntPtr]::new(-1)) { 'Invalid' }
            else { 'Available' }
    }
    if ($null -eq $idState) {
        $idState = if ($null -eq $processId) { 'Null' }
            elseif ($processId -isnot [int] -or $processId -le 0) { 'Invalid' }
            else { 'Available' }
    }
    if ($handleState -cne 'Available' -or $idState -cne 'Available') {
        $inner = if ($failures.Count -eq 1) { $failures[0] }
            elseif ($failures.Count -gt 1) { [AggregateException]::new('Process accessor failures.', $failures.ToArray()) }
            else { $null }
        $failure = [InvalidOperationException]::new(
            "ProcessIdentityUnavailable: $Role at $CallSite; Handle=$handleState; Id=$idState; kernel exit and EOF are UNPROVEN.", $inner)
        $failure.Data['CapCaptureCode'] = 'ProcessIdentityUnavailable'
        $failure.Data['Role'] = $Role
        $failure.Data['CallSite'] = $CallSite
        $failure.Data['HandleState'] = $handleState
        $failure.Data['IdState'] = $idState
        $failure.Data['AcquiredPid'] = if ($idState -ceq 'Available') { $processId } else { $null }
        $failure.Data['ExpectedPid'] = $ExpectedPid
        throw $failure
    }
    if ($null -ne $ExpectedPid -and $processId -ne $ExpectedPid) {
        $failure = [InvalidOperationException]::new("Tracked PID changed for $Role at $CallSite; acquired=$processId expected=$ExpectedPid.")
        $failure.Data['CapCaptureCode'] = 'ProcessIdentityMismatch'
        $failure.Data['AcquiredPid'] = $processId
        $failure.Data['ExpectedPid'] = $ExpectedPid
        throw $failure
    }
    return [pscustomobject]@{ Handle = $handle; Pid = $processId }
}

function Read-CapProcessSnapshot {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][Diagnostics.Process]$Process,
        [Parameter(Mandatory)][string]$Role,
        [Parameter(Mandatory)][string]$CallSite,
        [Nullable[int]]$ExpectedPid = $null,
        [ValidateRange(1, 10)][int]$MaximumAttempts = 3,
        [scriptblock]$KernelSnapshotReader,
        [scriptblock]$ImagePathReader,
        [scriptblock]$DelayAction
    )
    $firstPid = $null
    $firstCreationFileTimeUtc = $null
    for ($attempt = 1; $attempt -le $MaximumAttempts; $attempt++) {
        $requiredPid = if ($null -ne $firstPid) { [Nullable[int]]$firstPid } else { $ExpectedPid }
        $access = Read-CapProcessAccess -Process $Process -Role $Role -CallSite $CallSite -ExpectedPid $requiredPid
        $snapshot = if ($KernelSnapshotReader) {
            & $KernelSnapshotReader $access.Handle $access.Pid $attempt
        } else {
            [CapNative]::KernelSnapshot($access.Handle, $access.Pid)
        }
        if ($snapshot.ProcessId -ne $access.Pid -or
            ($null -ne $firstPid -and
                ($snapshot.ProcessId -ne $firstPid -or
                    $snapshot.CreationFileTimeUtc -ne $firstCreationFileTimeUtc))) {
            $failure = [InvalidOperationException]::new(
                "Process generation changed for $Role at $CallSite while retrying native image attestation.")
            $failure.Data['CapCaptureCode'] = 'ProcessIdentityMismatch'
            $failure.Data['AcquiredPid'] = $access.Pid
            $failure.Data['ExpectedPid'] = if ($null -ne $firstPid) { $firstPid } else { $ExpectedPid }
            $failure.Data['CreationFileTimeUtc'] = $snapshot.CreationFileTimeUtc
            $failure.Data['ExpectedCreationFileTimeUtc'] = $firstCreationFileTimeUtc
            $failure.Data['Attempts'] = $attempt
            throw $failure
        }
        if ($null -eq $firstPid) {
            $firstPid = $snapshot.ProcessId
            $firstCreationFileTimeUtc = $snapshot.CreationFileTimeUtc
        }
        if ($snapshot.IsExited) { return $snapshot }
        try {
            $snapshot.ImagePath = if ($ImagePathReader) {
                [string](& $ImagePathReader $access.Handle $access.Pid $attempt)
            } else {
                [CapNative]::ImagePath($access.Handle, $access.Pid)
            }
        } catch {
            $native = $_.Exception
            while ($native.InnerException) { $native = $native.InnerException }
            $nativeCode = if ($native -is [ComponentModel.Win32Exception]) { $native.NativeErrorCode } else { $null }
            if ($nativeCode -eq 5 -and $attempt -lt $MaximumAttempts) {
                if ($DelayAction) { & $DelayAction $attempt }
                else { Start-Sleep -Milliseconds 50 }
                continue
            }
            $failure = [InvalidOperationException]::new(
                "ProcessImageAttestationUnavailable: $Role at $CallSite; PID=$($access.Pid); Win32=$nativeCode; attempts=$attempt; kernel exit and EOF are UNPROVEN.",
                $_.Exception)
            $failure.Data['CapCaptureCode'] = 'ProcessImageAttestationUnavailable'
            $failure.Data['Role'] = $Role
            $failure.Data['CallSite'] = $CallSite
            $failure.Data['AcquiredPid'] = $access.Pid
            $failure.Data['ExpectedPid'] = $ExpectedPid
            $failure.Data['CreationFileTimeUtc'] = $snapshot.CreationFileTimeUtc
            $failure.Data['NativeErrorCode'] = $nativeCode
            $failure.Data['Attempts'] = $attempt
            $failure.Data['MaximumAttempts'] = $MaximumAttempts
            $failure.Data['KernelExited'] = $false
            throw $failure
        }
        if ([string]::IsNullOrWhiteSpace($snapshot.ImagePath)) {
            throw "Native image query returned an empty path for live $Role PID $($access.Pid)."
        }
        return $snapshot
    }
    throw "Native image attestation loop ended unexpectedly for $Role at $CallSite."
}

function Get-CapProcessIdentity {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][System.Diagnostics.Process]$Process,
        [Parameter(Mandatory)][string]$ExpectedImagePath,
        [Parameter(Mandatory)][string]$Role,
        [int]$ExpectedParentPid = -1,
        [int]$ExpectedSessionId = -1
    )
    Write-CapTrace -Command $MyInvocation.MyCommand.Name -Parameters $PSBoundParameters


    $snapshot = Read-CapProcessSnapshot -Process $Process -Role $Role `
        -CallSite 'Get-CapProcessIdentity.InitialSnapshot'
    $expected = ConvertTo-CapImagePath -Path $ExpectedImagePath
    if (-not $snapshot.IsExited -and (ConvertTo-CapImagePath -Path $snapshot.ImagePath) -ine $expected) {
        throw "Live $Role executable mismatch: $($snapshot.ImagePath) != $expected."
    }
    $metadata = $null
    # Observability (records the ACTUAL terminal classification and whether the
    # conclusion was governed by a retained kernel exit; never a mere alias of the
    # metadata-observed flag).
    $terminalState = if ($snapshot.IsExited) { 'KernelExitedBeforeQuery' } else { $null }
    $concludedGoneByKernelExit = [bool]$snapshot.IsExited
    if (-not $snapshot.IsExited) {
        for ($attempt = 0; $attempt -lt 20; $attempt++) {
            $state = Read-CapProcessMetadataState -Pid $snapshot.ProcessId
            # The retained kernel handle governs an Absent/Incomplete reading. EOF is
            # proven later by the launch caller, so the loop passes BothStreamsEofReached
            # = $false and treats either exited disposition as "break and defer the EOF
            # gate to the caller".
            $snapshot = Read-CapProcessSnapshot -Process $Process -Role $Role `
                -CallSite 'Get-CapProcessIdentity.MetadataSnapshot' -ExpectedPid $snapshot.ProcessId
            $disposition = Resolve-CapAttestationDisposition -State $state.State `
                -KernelExited ([bool]$snapshot.IsExited) -BothStreamsEofReached $false
            $terminalState = if ($snapshot.IsExited) { "KernelExitedWith$($state.State)" } else { $state.State }
            if ($disposition -eq 'UseMetadata') { $metadata = $state.Metadata; break }
            if ($disposition -eq 'GoneByKernelExit' -or $disposition -eq 'RequireBothEofBeforeGone') {
                $concludedGoneByKernelExit = $true; break
            }
            if ($disposition -eq 'RefuseLiveIncomplete') {
                # A torn-down row on a still-live owned child is refused outright,
                # exactly as main did; it is never retried into a passing outcome.
                throw "Live $Role PID $($snapshot.ProcessId) has incomplete current CIM metadata; refusing ownership inference."
            }
            # RetryAbsent: not yet listed on a live child -> bounded startup re-poll.
            Start-Sleep -Milliseconds 50
        }
        if ($null -eq $metadata -and -not $concludedGoneByKernelExit -and -not $snapshot.IsExited -and
            ($ExpectedParentPid -lt 0 -or $ExpectedSessionId -lt 0)) {
            throw "Live $Role PID $($snapshot.ProcessId) has no current CIM metadata."
        }
    }
    $expectedMetadataMatches = if ($metadata) {
        ($ExpectedParentPid -lt 0 -or $metadata.ParentPid -eq $ExpectedParentPid) -and
        ($ExpectedSessionId -lt 0 -or $metadata.SessionId -eq $ExpectedSessionId)
    } else { $null }
    $identity = [pscustomobject]@{
        Process = $Process
        Pid = $snapshot.ProcessId
        CreationFileTimeUtc = $snapshot.CreationFileTimeUtc
        ImagePath = if ($snapshot.ImagePath) { ConvertTo-CapImagePath -Path $snapshot.ImagePath } else { $expected }
        ExpectedImagePath = $expected
        Role = $Role
        ParentPid = if ($ExpectedParentPid -ge 0) { $ExpectedParentPid } elseif ($metadata) { $metadata.ParentPid } else { $null }
        SessionId = if ($ExpectedSessionId -ge 0) { $ExpectedSessionId } elseif ($metadata) { $metadata.SessionId } else { $null }
        InitialMetadataObserved = $null -ne $metadata
        InitialMetadataMatchesExpected = $expectedMetadataMatches
        AttestationTerminalState = $terminalState
        ConcludedGoneByKernelExit = $concludedGoneByKernelExit
    }
    if ($metadata) { $null = Assert-CapMetadataRecord -Identity $identity -Metadata $metadata }
    return $identity
}

function Convert-CapCimCreationTime {
    param([Parameter(Mandatory)]$Value)
    Write-CapTrace -Command $MyInvocation.MyCommand.Name -Parameters $PSBoundParameters


    if ($Value -is [DateTime]) { $date = $Value.ToUniversalTime() }
    elseif ($Value -is [string]) { $date = [Management.ManagementDateTimeConverter]::ToDateTime($Value).ToUniversalTime() }
    else { throw "Unsupported CIM CreationDate type: $($Value.GetType().FullName)" }
    return $date.ToFileTimeUtc()
}

function Assert-CapDescendantLifetime {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][long]$ParentCreationFileTimeUtc,
        [Parameter(Mandatory)][long]$ChildCreationFileTimeUtc,
        [long]$ParentExitFileTimeUtc = 0
    )
    Write-CapTrace -Command $MyInvocation.MyCommand.Name -Parameters $PSBoundParameters


    if ($ChildCreationFileTimeUtc -lt $ParentCreationFileTimeUtc -or
        ($ParentExitFileTimeUtc -gt 0 -and $ChildCreationFileTimeUtc -gt $ParentExitFileTimeUtc)) {
        throw "Child generation $ChildCreationFileTimeUtc is outside parent lifetime $ParentCreationFileTimeUtc..$ParentExitFileTimeUtc."
    }
    return $true
}

function Test-CapGraphAppRootRole {
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$Role)
    Write-CapTrace -Command $MyInvocation.MyCommand.Name -Parameters $PSBoundParameters


    return $Role -match '^graphcode-app-(before|after)-(normal|actions)$'
}

function Read-CapProcessMetadataState {
    [CmdletBinding()]
    param([Parameter(Mandatory)][int]$Pid)
    Write-CapTrace -Command $MyInvocation.MyCommand.Name -Parameters $PSBoundParameters


    # Classify the current Win32_Process reading without inferring liveness:
    #   Absent     - no single matching row (the PID is not currently listed)
    #   Incomplete - a row exists but a required field is torn down/unreadable
    #   Complete    - a fully populated owned-process row
    # The caller decides what Absent/Incomplete means by consulting the retained
    # kernel handle; this function never treats a missing field as proof of death.
    $rows = @(Get-CimInstance -ClassName Win32_Process -Filter "ProcessId = $Pid" -ErrorAction Stop)
    if ($rows.Count -ne 1) { return [pscustomobject]@{ State = 'Absent'; Metadata = $null } }
    $row = $rows[0]
    if ($null -eq $row.CreationDate -or [string]::IsNullOrWhiteSpace([string]$row.ExecutablePath) -or
        [string]::IsNullOrWhiteSpace([string]$row.CommandLine) -or $null -eq $row.ParentProcessId) {
        return [pscustomobject]@{ State = 'Incomplete'; Metadata = $null }
    }
    return [pscustomobject]@{
        State = 'Complete'
        Metadata = [pscustomobject]@{
            Pid = [int]$row.ProcessId
            ParentPid = [int]$row.ParentProcessId
            SessionId = [int]$row.SessionId
            CreationFileTimeUtc = Convert-CapCimCreationTime $row.CreationDate
            ImagePath = ConvertTo-CapImagePath -Path ([string]$row.ExecutablePath)
            CommandLine = [string]$row.CommandLine
        }
    }
}

function Resolve-CapAttestationDisposition {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][ValidateSet('Complete', 'Incomplete', 'Absent')][string]$State,
        [Parameter(Mandatory)][bool]$KernelExited,
        [Parameter(Mandatory)][bool]$BothStreamsEofReached
    )
    Write-CapTrace -Command $MyInvocation.MyCommand.Name -Parameters $PSBoundParameters


    # Pure decision rule bound to the (observed CIM classification x retained-kernel
    # exit x both-stream EOF) matrix. No process, I/O or timing. It encodes two
    # invariants: the retained kernel handle governs an Absent/Incomplete reading,
    # and a genuinely-gone conclusion requires both redirected streams to have
    # reached bounded EOF - a kernel exit alone never suffices.
    #   UseMetadata              - live child, complete row; attest with it.
    #   RefuseLiveIncomplete     - live child, torn-down row; refuse immediately.
    #   RetryAbsent              - live child, not yet listed; bounded startup re-poll.
    #   GoneByKernelExit         - kernel exited AND both streams reached EOF; gone.
    #   RequireBothEofBeforeGone - kernel exited but EOF not yet proven; not gone.
    if (-not $KernelExited) {
        switch ($State) {
            'Complete' { return 'UseMetadata' }
            'Incomplete' { return 'RefuseLiveIncomplete' }
            'Absent' { return 'RetryAbsent' }
        }
    }
    if ($BothStreamsEofReached) { return 'GoneByKernelExit' }
    return 'RequireBothEofBeforeGone'
}

function Get-CapCurrentMetadata {
    [CmdletBinding()]
    param([Parameter(Mandatory)][int]$Pid)
    Write-CapTrace -Command $MyInvocation.MyCommand.Name -Parameters $PSBoundParameters


    # Strict contract (unchanged): a complete reading returns the metadata record,
    # an absent reading returns $null, and an incomplete reading is refused. Callers
    # that must distinguish incomplete from absent use Read-CapProcessMetadataState.
    $state = Read-CapProcessMetadataState -Pid $Pid
    if ($state.State -eq 'Incomplete') {
        throw "Live PID $Pid has incomplete current CIM metadata; refusing ownership inference."
    }
    return $state.Metadata
}

function Assert-CapMetadataRecord {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]$Identity,
        [AllowNull()]$Metadata
    )
    Write-CapTrace -Command $MyInvocation.MyCommand.Name -Parameters $PSBoundParameters


    if ($null -eq $Metadata) { throw "Current CIM metadata is missing for live PID $($Identity.Pid); refusing." }
    if ([string]::IsNullOrWhiteSpace([string]$Metadata.CommandLine) -or
        [string]::IsNullOrWhiteSpace([string]$Metadata.ImagePath) -or
        $null -eq $Metadata.CreationFileTimeUtc -or $null -eq $Metadata.ParentPid -or
        $null -eq $Metadata.SessionId) {
        throw "Current CIM metadata is incomplete for live PID $($Identity.Pid); refusing."
    }
    $tolerance = [TimeSpan]::FromMilliseconds(100).Ticks
    if ([int]$Metadata.Pid -ne [int]$Identity.Pid -or
        [Math]::Abs([double]([long]$Metadata.CreationFileTimeUtc - [long]$Identity.CreationFileTimeUtc)) -gt $tolerance -or
        (ConvertTo-CapImagePath -Path ([string]$Metadata.ImagePath)) -ine
        (ConvertTo-CapImagePath -Path ([string]$Identity.ExpectedImagePath)) -or
        [int]$Metadata.ParentPid -ne [int]$Identity.ParentPid -or
        [int]$Metadata.SessionId -ne [int]$Identity.SessionId) {
        throw "Current CIM metadata no longer identifies owned PID $($Identity.Pid); refusing."
    }
    return $true
}

function Assert-CapProcessIdentity {
    [CmdletBinding()]
    param([Parameter(Mandatory)]$Identity)
    Write-CapTrace -Command $MyInvocation.MyCommand.Name -Parameters $PSBoundParameters


    $snapshot = Read-CapProcessSnapshot -Process $Identity.Process -Role $Identity.Role `
        -CallSite 'Assert-CapProcessIdentity.Snapshot' -ExpectedPid $Identity.Pid
    if ($snapshot.IsExited) { return [pscustomobject]@{ State = 'Exited'; Snapshot = $snapshot; Metadata = $null } }
    if ($snapshot.ProcessId -ne $Identity.Pid -or
        $snapshot.CreationFileTimeUtc -ne [long]$Identity.CreationFileTimeUtc -or
        (ConvertTo-CapImagePath -Path $snapshot.ImagePath) -ine
        (ConvertTo-CapImagePath -Path $Identity.ExpectedImagePath)) {
        throw "Kernel process identity changed for live PID $($Identity.Pid); refusing."
    }
    $state = Read-CapProcessMetadataState -Pid $Identity.Pid
    if ($state.State -ne 'Complete') {
        # A missing or incomplete reading is governed by the retained kernel handle,
        # never treated as proof of death on its own. If the owned generation has
        # exited, report it exited; if it is still live, an incomplete/absent row
        # is a refusal, not a silent pass.
        $access = Read-CapProcessAccess -Process $Identity.Process -Role $Identity.Role `
            -CallSite 'Assert-CapProcessIdentity.MetadataExit' -ExpectedPid $Identity.Pid
        if ([CapNative]::IsExited($access.Handle, $access.Pid)) { return [pscustomobject]@{ State = 'Exited'; Snapshot = $snapshot; Metadata = $null } }
        throw "Live PID $($Identity.Pid) has no complete current CIM row; refusing."
    }
    $metadata = $state.Metadata
    $null = Assert-CapMetadataRecord -Identity $Identity -Metadata $metadata
    return [pscustomobject]@{ State = 'Live'; Snapshot = $snapshot; Metadata = $metadata }
}

function Stop-CapManagedProcess {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]$Identity,
        [uint32]$ExitCode = 125,
        [ValidateRange(1, 30000)][int]$TimeoutMilliseconds = 5000
    )
    Write-CapTrace -Command $MyInvocation.MyCommand.Name -Parameters $PSBoundParameters


    $verified = Assert-CapProcessIdentity -Identity $Identity
    if ($verified.State -eq 'Exited') {
        return [pscustomobject]@{ Pid = $Identity.Pid; Role = $Identity.Role; Result = 'SKIP_GENUINELY_EXITED_KERNEL' }
    }
    $access = Read-CapProcessAccess -Process $Identity.Process -Role $Identity.Role `
        -CallSite 'Stop-CapManagedProcess.Terminate' -ExpectedPid $Identity.Pid
    $terminated = [CapNative]::Terminate($access.Handle, $access.Pid, $ExitCode, $TimeoutMilliseconds)
    if (-not [CapNative]::IsExited($access.Handle, $access.Pid)) { throw "Owned process PID $($Identity.Pid) remains live after guarded termination." }
    return [pscustomobject]@{ Pid = $Identity.Pid; Role = $Identity.Role
        Result = if ($terminated) { 'TERMINATED_GUARDED_HANDLE' } else { 'EXITED_DURING_GUARDED_STOP' } }
}

function Wait-CapManagedProcess {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]$Run,
        [Parameter(Mandatory)][DateTime]$DeadlineUtc,
        [ValidateRange(10, 1000)][int]$PollMilliseconds = 100
    )
    Write-CapTrace -Command $MyInvocation.MyCommand.Name -Parameters $PSBoundParameters


    $process = $Run.Identity.Process
    $null = Read-CapProcessAccess -Process $process -Role $Run.Identity.Role `
        -CallSite 'Wait-CapManagedProcess.Wait' -ExpectedPid $Run.Identity.Pid
    while ([DateTime]::UtcNow -lt $DeadlineUtc) {
        $remaining = [int][Math]::Max(1, [Math]::Min(
            $PollMilliseconds,
            [Math]::Ceiling(($DeadlineUtc - [DateTime]::UtcNow).TotalMilliseconds)
        ))
        if ($process.WaitForExit($remaining)) {
            return [pscustomobject]@{
                State = 'Exited'
                ExitCode = $process.ExitCode
                CompletedUtc = [DateTime]::UtcNow
            }
        }
    }
    return [pscustomobject]@{ State = 'TimedOut'; ExitCode = $null; CompletedUtc = [DateTime]::UtcNow }
}

function Invoke-CapLaunchRollback {
    [CmdletBinding()]
    param([Parameter(Mandatory)]$LaunchRecord)
    Write-CapTrace -Command $MyInvocation.MyCommand.Name -Parameters $PSBoundParameters


    $process = $LaunchRecord.Process
    $snapshot = Read-CapProcessSnapshot -Process $process -Role $LaunchRecord.Role `
        -CallSite 'Invoke-CapLaunchRollback.InitialSnapshot' -ExpectedPid $LaunchRecord.AcquiredPid
    $LaunchRecord.AcquiredPid = $snapshot.ProcessId
    $result = $null
    if ($snapshot.IsExited) {
        $result = 'SKIP_GENUINELY_EXITED_KERNEL'
    } else {
        $metadata = $null
        for ($attempt = 0; $attempt -lt 20; $attempt++) {
            $metadata = Get-CapCurrentMetadata -Pid $snapshot.ProcessId
            if ($metadata) { break }
            $snapshot = Read-CapProcessSnapshot -Process $process -Role $LaunchRecord.Role `
                -CallSite 'Invoke-CapLaunchRollback.MetadataSnapshot' -ExpectedPid $snapshot.ProcessId
            if ($snapshot.IsExited) { break }
            Start-Sleep -Milliseconds 50
        }
        if ($snapshot.IsExited) {
            $result = 'SKIP_GENUINELY_EXITED_KERNEL'
        } elseif ($null -eq $metadata) {
            throw "Rollback refused for live PID $($snapshot.ProcessId): current process metadata is unavailable."
        } else {
            $expectedPath = ConvertTo-CapImagePath -Path $LaunchRecord.ExpectedImagePath
            if ($metadata.Pid -ne $snapshot.ProcessId -or
                [Math]::Abs([double]([long]$metadata.CreationFileTimeUtc - [long]$snapshot.CreationFileTimeUtc)) -gt
                [TimeSpan]::FromMilliseconds(100).Ticks -or
                $metadata.ImagePath -ine $expectedPath -or
                $metadata.ParentPid -ne $LaunchRecord.ExpectedParentPid -or
                $metadata.SessionId -ne $LaunchRecord.ExpectedSessionId) {
                throw "Rollback refused for live PID $($snapshot.ProcessId): current kernel/CIM identity differs from the held launch record."
            }
            $identity = [pscustomobject]@{
                Process = $process
                Pid = $snapshot.ProcessId
                CreationFileTimeUtc = $snapshot.CreationFileTimeUtc
                ImagePath = $expectedPath
                ExpectedImagePath = $expectedPath
                Role = $LaunchRecord.Role
                ParentPid = $LaunchRecord.ExpectedParentPid
                SessionId = $LaunchRecord.ExpectedSessionId
                InitialMetadataObserved = $true
                InitialMetadataMatchesExpected = $true
            }
            $null = Assert-CapMetadataRecord -Identity $identity -Metadata $metadata
            $stop = Stop-CapManagedProcess -Identity $identity -TimeoutMilliseconds 5000
            $result = $stop.Result
        }
    }
    if ($null -eq $LaunchRecord.StdoutTask) { $LaunchRecord.StdoutTask = $process.StandardOutput.ReadToEndAsync() }
    if ($null -eq $LaunchRecord.StderrTask) { $LaunchRecord.StderrTask = $process.StandardError.ReadToEndAsync() }
    if (-not $LaunchRecord.StdoutTask.Wait(2000)) { throw "Rollback stdout reader did not reach bounded EOF for PID $($snapshot.ProcessId)." }
    if (-not $LaunchRecord.StderrTask.Wait(2000)) { throw "Rollback stderr reader did not reach bounded EOF for PID $($snapshot.ProcessId)." }
    $stdout = [string]$LaunchRecord.StdoutTask.Result
    $stderr = [string]$LaunchRecord.StderrTask.Result
    $access = Read-CapProcessAccess -Process $process -Role $LaunchRecord.Role `
        -CallSite 'Invoke-CapLaunchRollback.FinalExit' -ExpectedPid $snapshot.ProcessId
    if (-not [CapNative]::IsExited($access.Handle, $access.Pid)) { throw "Rollback left live PID $($access.Pid)." }
    return [pscustomobject]@{
        Pid = $access.Pid
        Role = $LaunchRecord.Role
        ExpectedPath = $LaunchRecord.ExpectedImagePath
        CreationFileTimeUtc = $snapshot.CreationFileTimeUtc
        Result = $result
        KernelExited = $true
        StdoutEof = $true
        StderrEof = $true
        StdoutBytes = [Text.Encoding]::UTF8.GetByteCount($stdout)
        StderrBytes = [Text.Encoding]::UTF8.GetByteCount($stderr)
    }
}

function Complete-CapFailedLaunch {
    [CmdletBinding()]
    param([Parameter(Mandatory)]$LaunchRecord, [Parameter(Mandatory)][Exception]$StartFailure)
    $LaunchRecord.StartFailure = $StartFailure.Message
    $LaunchRecord.StartFailureException = $StartFailure
    if ($null -eq $LaunchRecord.AcquiredPid -and $StartFailure.Data['AcquiredPid'] -is [int]) {
        $LaunchRecord.AcquiredPid = $StartFailure.Data['AcquiredPid']
    }
    $pidText = if ($null -ne $LaunchRecord.AcquiredPid) { [string]$LaunchRecord.AcquiredPid } else { 'UNAVAILABLE' }
    try {
        $rollback = Invoke-CapLaunchRollback -LaunchRecord $LaunchRecord
        $script:CapLastRollbackReceipt = $rollback
        $null = $script:CapPendingLaunches.Remove($LaunchRecord)
        $LaunchRecord.Process.Dispose()
    } catch {
        $LaunchRecord.RollbackFailure = $_.Exception.Message
        $LaunchRecord.RollbackFailureException = $_.Exception
        $script:CapLastRollbackReceipt = [pscustomobject]@{
            Pid = $LaunchRecord.AcquiredPid
            Role = $LaunchRecord.Role
            ExpectedPath = $LaunchRecord.ExpectedImagePath
            CreationFileTimeUtc = if ($LaunchRecord.Snapshot) { $LaunchRecord.Snapshot.CreationFileTimeUtc } else { $null }
            KernelExited = if ($LaunchRecord.Snapshot) { [bool]$LaunchRecord.Snapshot.IsExited } else { $null }
            RollbackFailure = $LaunchRecord.RollbackFailure
            RefusedUnsafeTermination = $true
        }
        $failure = [InvalidOperationException]::new(
            "Process.Start identity attestation failed for $($LaunchRecord.Role) PID ${pidText}: $($StartFailure.Message); guarded rollback also failed: $($LaunchRecord.RollbackFailure).",
            [AggregateException]::new('Primary attestation and guarded rollback failures.',
                [Exception[]]@($StartFailure, $LaunchRecord.RollbackFailureException)))
        foreach ($key in $StartFailure.Data.Keys) { $failure.Data[$key] = $StartFailure.Data[$key] }
        throw $failure
    }
    $failure = [InvalidOperationException]::new(
        "Process.Start identity attestation failed for $($LaunchRecord.Role) PID ${pidText}: $($StartFailure.Message); guarded rollback=$($rollback.Result), stdoutEOF=$($rollback.StdoutEof), stderrEOF=$($rollback.StderrEof).",
        $StartFailure)
    foreach ($key in $StartFailure.Data.Keys) { $failure.Data[$key] = $StartFailure.Data[$key] }
    throw $failure
}

function Start-CapManagedProcessCore {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$FilePath,
        [Parameter(Mandatory)][AllowEmptyCollection()][AllowEmptyString()][string[]]$ArgumentList,
        [Parameter(Mandatory)][string]$WorkingDirectory,
        [Parameter(Mandatory)][string]$Role,
        [hashtable]$Environment = @{},
        [switch]$CloseStdin,
        [switch]$HoldStdin,
        [scriptblock]$AttestationOverride
    )
    Write-CapTrace -Command $MyInvocation.MyCommand.Name -Parameters $PSBoundParameters


    $fullPath = [IO.Path]::GetFullPath($FilePath)
    if (-not (Test-Path -LiteralPath $fullPath -PathType Leaf)) { throw "Executable missing: $fullPath" }
    $parentMetadata = Get-CapCurrentMetadata -Pid $PID
    if ($null -eq $parentMetadata) { throw "Cannot establish current metadata for launcher PID $PID." }
    $startInfo = [Diagnostics.ProcessStartInfo]::new()
    $startInfo.FileName = $fullPath
    $startInfo.WorkingDirectory = [IO.Path]::GetFullPath($WorkingDirectory)
    $startInfo.UseShellExecute = $false
    $startInfo.CreateNoWindow = $true
    $startInfo.RedirectStandardOutput = $true
    $startInfo.RedirectStandardError = $true
    if ($CloseStdin -and $HoldStdin) { throw 'Cannot both close and hold the launch stdin gate.' }
    $startInfo.RedirectStandardInput = [bool]($CloseStdin -or $HoldStdin)
    foreach ($argument in $ArgumentList) { $startInfo.ArgumentList.Add($argument) }
    foreach ($key in @($startInfo.Environment.Keys)) {
        if ([string]$key -like 'GRAPHCODE_*' -or [string]$key -like 'ZMX_*') {
            $null = $startInfo.Environment.Remove([string]$key)
        }
    }
    foreach ($key in $Environment.Keys) { $startInfo.Environment[[string]$key] = [string]$Environment[$key] }
    $process = [Diagnostics.Process]::Start($startInfo)
    if ($null -eq $process) { throw "Process.Start returned null for $Role." }
    $launchRecord = [pscustomobject]@{
        Process = $process
        ExpectedImagePath = $fullPath
        ExpectedParentPid = $PID
        ExpectedSessionId = $parentMetadata.SessionId
        Role = $Role
        StartInfo = $startInfo
        Snapshot = $null
        AcquiredPid = $null
        StdoutTask = $null
        StderrTask = $null
        Identity = $null
        StartFailure = $null
        RollbackFailure = $null
        StartFailureException = $null
        RollbackFailureException = $null
    }
    $script:CapPendingLaunches.Add($launchRecord)
    try {
        $launchRecord.Snapshot = Read-CapProcessSnapshot -Process $process -Role $Role `
            -CallSite 'Start-CapManagedProcessCore.InitialSnapshot'
        $launchRecord.AcquiredPid = $launchRecord.Snapshot.ProcessId
        $access = Read-CapProcessAccess -Process $process -Role $Role `
            -CallSite 'Start-CapManagedProcessCore.TraceHandle' -ExpectedPid $launchRecord.AcquiredPid
        $launchRecord.StdoutTask = $process.StandardOutput.ReadToEndAsync()
        $launchRecord.StderrTask = $process.StandardError.ReadToEndAsync()
        Write-CapTrace -Command 'Process.Start' -Parameters @{
            FilePath = $fullPath; ArgumentList = $ArgumentList; Role = $Role
            Pid = $access.Pid; CreationFileTimeUtc = $launchRecord.Snapshot.CreationFileTimeUtc
            HeldKernelHandle = $access.Handle.ToInt64(); ExpectedParentPid = $PID
            ExpectedSessionId = $parentMetadata.SessionId
        }
        if (-not $launchRecord.Snapshot.IsExited -and
            (ConvertTo-CapImagePath -Path $launchRecord.Snapshot.ImagePath) -ine $fullPath) {
            throw "Kernel image path mismatch after Process.Start for $Role."
        }
        $identity = if ($AttestationOverride) {
            & $AttestationOverride $process $fullPath $Role $PID $parentMetadata.SessionId
        } else {
            Get-CapProcessIdentity -Process $process -ExpectedImagePath $fullPath -Role $Role `
                -ExpectedParentPid $PID -ExpectedSessionId $parentMetadata.SessionId
        }
        if ($identity.Pid -ne $launchRecord.AcquiredPid -or $identity.CreationFileTimeUtc -ne $launchRecord.Snapshot.CreationFileTimeUtc) {
            throw "Identity attestor returned a different kernel generation for $Role."
        }
        $access = Read-CapProcessAccess -Process $process -Role $Role `
            -CallSite 'Start-CapManagedProcessCore.AttestationExit' -ExpectedPid $launchRecord.AcquiredPid
        $exitedDuringAttestation = [CapNative]::IsExited($access.Handle, $access.Pid)
        if (-not $exitedDuringAttestation) {
            if (-not $identity.InitialMetadataObserved -or -not $identity.InitialMetadataMatchesExpected) {
                throw "Live $Role PID $($launchRecord.AcquiredPid) lacks a complete expected-parent/session attestation."
            }
            # Consume the verification result: the child can exit during this final
            # assertion, and that exit must also be routed through the shared EOF gate
            # rather than silently accepted.
            $verified = Assert-CapProcessIdentity -Identity $identity
            if ($verified.State -eq 'Exited') { $exitedDuringAttestation = $true }
        }
        if ($exitedDuringAttestation) {
            # The owned generation exited during attestation. Route the final gone
            # decision through the same pure decision seam: a retained kernel exit is
            # accepted as genuinely gone ONLY when both redirected streams have reached
            # bounded EOF, never from a missing or incomplete CIM reading alone. Every
            # attestation-time exit, including one discovered inside the final assertion,
            # passes through this one gate.
            $bothEof = $launchRecord.StdoutTask.Wait(2000) -and $launchRecord.StderrTask.Wait(2000)
            $final = Resolve-CapAttestationDisposition -State 'Absent' -KernelExited $true -BothStreamsEofReached $bothEof
            if ($final -cne 'GoneByKernelExit') {
                throw "Exited $Role PID $($launchRecord.AcquiredPid) did not reach bounded stdout/stderr EOF; cannot attest it genuinely gone."
            }
        }
        $launchRecord.Identity = $identity
        if ($CloseStdin) { $process.StandardInput.Close() }
        $null = $script:CapPendingLaunches.Remove($launchRecord)
    } catch {
        Complete-CapFailedLaunch -LaunchRecord $launchRecord -StartFailure $_.Exception
    }
    return [pscustomobject]@{
        Identity = $identity
        StdoutTask = $launchRecord.StdoutTask
        StderrTask = $launchRecord.StderrTask
        StartInfo = $startInfo
        StdinClosed = [bool]$CloseStdin
        StartedUtc = [DateTime]::UtcNow
    }
}

function Start-CapManagedProcess {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$FilePath,
        [Parameter(Mandatory)][AllowEmptyCollection()][AllowEmptyString()][string[]]$ArgumentList,
        [Parameter(Mandatory)][string]$WorkingDirectory,
        [Parameter(Mandatory)][string]$Role,
        [hashtable]$Environment = @{},
        [switch]$CloseStdin,
        [switch]$HoldStdin
    )
    Write-CapTrace -Command $MyInvocation.MyCommand.Name -Parameters $PSBoundParameters

    if ($script:CapTraceFailures.Count -gt 0) { throw 'Capture tracing failed; refusing a new process launch.' }

    return Start-CapManagedProcessCore @PSBoundParameters
}

function Test-CapManagedProcessRollback {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$ProcessPath,
        [Parameter(Mandatory)][string]$WorkingDirectory
    )
    Write-CapTrace -Command $MyInvocation.MyCommand.Name -Parameters $PSBoundParameters


    New-Item -ItemType Directory -Path $WorkingDirectory -Force | Out-Null
    $script:CapLastRollbackReceipt = $null
    $injectFailure = {
        param($Process, $ExpectedPath, $Role, $ParentPid, $SessionId)
        $identity = Get-CapProcessIdentity -Process $Process -ExpectedImagePath $ExpectedPath -Role $Role `
            -ExpectedParentPid $ParentPid -ExpectedSessionId $SessionId
        if (-not $identity.InitialMetadataObserved -or -not $identity.InitialMetadataMatchesExpected) {
            throw 'Failure injection could not first establish the child identity.'
        }
        throw 'INJECTED_IDENTITY_ATTESTATION_FAILURE'
    }.GetNewClosure()
    try {
        $null = Start-CapManagedProcessCore -FilePath $ProcessPath -ArgumentList @(
            '-NoProfile', '-Command', 'Start-Sleep -Seconds 10'
        ) `
            -WorkingDirectory $WorkingDirectory -Role 'rollback-failure-injection' -AttestationOverride $injectFailure
        throw 'Identity attestation failure injection unexpectedly returned a child.'
    } catch {
        if ($_.Exception.Message -like 'Identity attestation failure injection unexpectedly returned*') { throw }
        if ($_.Exception.Message -notlike '*INJECTED_IDENTITY_ATTESTATION_FAILURE*') { throw }
    }
    if ($script:CapPendingLaunches.Count -ne 0) { throw "Unreturned child launch records remain: $($script:CapPendingLaunches.Count)." }
    if ($null -eq $script:CapLastRollbackReceipt -or
        -not $script:CapLastRollbackReceipt.KernelExited -or
        -not $script:CapLastRollbackReceipt.StdoutEof -or
        -not $script:CapLastRollbackReceipt.StderrEof) {
        throw 'Failure-injected child rollback did not prove kernel exit and both bounded EOF readers.'
    }
    return $script:CapLastRollbackReceipt
}

function Get-CapPendingLaunches {
    [CmdletBinding()]
    param()
    Write-CapTrace -Command $MyInvocation.MyCommand.Name -Parameters $PSBoundParameters


    return @($script:CapPendingLaunches | ForEach-Object {
        $record = $_
        $kernelExited = $null
        $kernelProbeFailure = $null
        $kernelProbeFailureDetails = $null
        try {
            $access = Read-CapProcessAccess -Process $record.Process -Role $record.Role `
                -CallSite 'Get-CapPendingLaunches.KernelProbe' -ExpectedPid $record.AcquiredPid
            $kernelExited = [CapNative]::IsExited($access.Handle, $access.Pid)
        }
        catch [InvalidOperationException], [ComponentModel.Win32Exception] {
            $kernelProbeFailure = $_.Exception.ToString()
            $kernelProbeFailureDetails = $_.Exception.Data
        }
        [pscustomobject]@{
            Pid = $record.AcquiredPid
            Role = $record.Role
            ExpectedPath = $record.ExpectedImagePath
            CreationFileTimeUtc = if ($record.Snapshot) { $record.Snapshot.CreationFileTimeUtc } else { $null }
            ExpectedParentPid = $record.ExpectedParentPid
            ExpectedSessionId = $record.ExpectedSessionId
            StartFailure = $record.StartFailure
            RollbackFailure = $record.RollbackFailure
            StartFailureDetails = if ($record.StartFailureException) { $record.StartFailureException.Data } else { $null }
            RollbackFailureDetails = if ($record.RollbackFailureException) { $record.RollbackFailureException.Data } else { $null }
            KernelExited = $kernelExited
            KernelProbeFailure = $kernelProbeFailure
            KernelProbeFailureDetails = $kernelProbeFailureDetails
        }
    })
}

function Get-CapExcludedDescendants {
    [CmdletBinding()]
    param()
    Write-CapTrace -Command $MyInvocation.MyCommand.Name -Parameters $PSBoundParameters


    return @($script:CapExcludedDescendants.ToArray())
}

function Resolve-CapPendingLaunches {
    [CmdletBinding()]
    param()
    Write-CapTrace -Command $MyInvocation.MyCommand.Name -Parameters $PSBoundParameters


    $results = [Collections.Generic.List[object]]::new()
    $failures = [Collections.Generic.List[string]]::new()
    $exceptions = [Collections.Generic.List[Exception]]::new()
    foreach ($record in $script:CapPendingLaunches.ToArray()) {
        try {
            $receipt = Invoke-CapLaunchRollback -LaunchRecord $record
            $results.Add($receipt)
            $null = $script:CapPendingLaunches.Remove($record)
            $record.Process.Dispose()
        } catch {
            $pidText = if ($null -ne $record.AcquiredPid) { [string]$record.AcquiredPid } else { 'UNAVAILABLE' }
            $failures.Add("PID $pidText role=$($record.Role): $($_.Exception.Message)")
            $exceptions.Add($_.Exception)
        }
    }
    if ($failures.Count) {
        throw [InvalidOperationException]::new("Pending launch rollback refused or failed: $($failures -join '; ')",
            [AggregateException]::new('Pending launch rollback failures.', $exceptions.ToArray()))
    }
    return @($results)
}

function Test-CapAppZmxCommand {
    param(
        [Parameter(Mandatory)][string]$CommandLine,
        [Parameter(Mandatory)][string]$ZmxPath,
        [Parameter(Mandatory)][string]$SessionPrefix,
        [string[]]$ExactSessionNames = @()
    )
    $arguments = [CapNative]::CommandArguments($CommandLine)
    if ($arguments.Count -lt 2 -or
        (ConvertTo-CapImagePath $arguments[0]) -ine (ConvertTo-CapImagePath $ZmxPath)) { return $false }
    if ($arguments.Count -eq 2 -and $arguments[1] -ceq 'ls') { return $true }
    $sessions = @()
    switch -CaseSensitive ($arguments[1]) {
        'attach' {
            if ($arguments.Count -ne 5 -or $arguments[3] -cne '--size' -or
                $arguments[4] -cnotmatch '^[1-9][0-9]*x[1-9][0-9]*$') { return $false }
            $sessions = @($arguments[2])
        }
        'resize' {
            if ($arguments.Count -ne 4 -or $arguments[3] -cnotmatch '^[1-9][0-9]*x[1-9][0-9]*$') { return $false }
            $sessions = @($arguments[2])
        }
        'kill' {
            if ($arguments.Count -lt 4 -or $arguments[-1] -cne '--force') { return $false }
            $sessions = @($arguments[2..($arguments.Count - 2)])
        }
        default { return $false }
    }
    if ($ExactSessionNames.Count -gt 0) {
        # Retain the D adapter's exact declared-session contract.
        $null = Test-CapDSessionCommand -CommandLine $CommandLine -SessionNames $ExactSessionNames
    }
    foreach ($session in $sessions) {
        if ($ExactSessionNames.Count -gt 0) {
            if ($session -cnotin $ExactSessionNames) { return $false }
        } elseif ($session -cne 'graphcode-11111111-1111-4111-8111-000000000001' -and
            $session -cnotmatch ('^graphcode-' + [regex]::Escape($SessionPrefix) +
                '-[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$')) {
            return $false
        }
    }
    return $true
}

function Get-CapAdvisoryOlderExclusion {
    param($Parent, $Context, [Management.Automation.ErrorRecord]$NativeFailure)
    $errorData = $NativeFailure.Exception.Data
    if ($errorData['CapCaptureCode'] -cne 'ProcessIdentityUnavailable' -or
        $errorData['CallSite'] -cne 'Get-CapOwnedDescendants.InitialSnapshot' -or
        $errorData['HandleState'] -cne 'GetterException' -or $errorData['IdState'] -cne 'Available' -or
        $errorData['AcquiredPid'] -isnot [int] -or
        $errorData['AcquiredPid'] -ne $Context.RawRow.ProcessId -or
        $errorData['ExpectedPid'] -ne $Context.RawRow.ProcessId) { return $null }
    $nativeError = $NativeFailure.Exception
    while ($null -ne $nativeError -and $nativeError -isnot [ComponentModel.Win32Exception]) {
        $nativeError = $nativeError.InnerException
    }
    if ($null -eq $nativeError -or $nativeError.NativeErrorCode -ne 5) { return $null }

    $parentSnapshot = Read-CapProcessSnapshot -Process $Parent.Process -Role $Parent.Role `
        -CallSite 'Get-CapOwnedDescendants.AdvisoryParentSnapshot' -ExpectedPid $Parent.Pid
    $Context.ParentNativeSnapshot = $parentSnapshot
    # Windows names no image for a process that has exited. Its held creation time still proves it.
    $parentImageDiffers = if ([string]::IsNullOrWhiteSpace($parentSnapshot.ImagePath)) {
        -not $parentSnapshot.IsExited
    } else {
        (ConvertTo-CapImagePath $parentSnapshot.ImagePath) -ine (ConvertTo-CapImagePath $Parent.ExpectedImagePath)
    }
    if ($Context.ParentCreationFileTimeUtc -isnot [long] -or $Context.ParentCreationFileTimeUtc -le 0 -or
        $parentSnapshot.CreationFileTimeUtc -le 0 -or
        $parentSnapshot.CreationFileTimeUtc -ne $Context.ParentCreationFileTimeUtc -or
        $parentImageDiffers) {
        throw "Advisory exclusion requires the saved held parent native generation for PID $($Parent.Pid); refusing."
    }
    $value = $Context.RawRow.CreationDate
    if ($value -is [DateTime] -and $value.Kind -ne [DateTimeKind]::Unspecified) {
        $creation = $value.ToFileTimeUtc()
    } elseif ($value -is [DateTimeOffset]) {
        $creation = $value.UtcDateTime.ToFileTimeUtc()
    } elseif ($value -is [string] -and $value -cmatch '^\d{14}\.\d{6}[+-]\d{3}$') {
        $creation = Convert-CapCimCreationTime $value
    } else {
        throw "Advisory candidate creation time is missing, unparseable or lacks an explicit time zone for PID $($Context.RawRow.ProcessId); refusing."
    }
    if ($creation -le 0) { throw "Advisory candidate creation time is nonpositive for PID $($Context.RawRow.ProcessId); refusing." }
    if ($creation -ge $parentSnapshot.CreationFileTimeUtc) { return $null }
    return [pscustomobject]@{
        Pid = [int]$Context.RawRow.ProcessId
        ParentPid = $Parent.Pid
        ParentCreationFileTimeUtc = $parentSnapshot.CreationFileTimeUtc
        ParentExitFileTimeUtc = $parentSnapshot.ExitFileTimeUtc
        CandidateCreationFileTimeUtc = $creation
        CandidateCreationSource = 'ADVISORY_CIM_NOT_NATIVE'
        ParentCreationSource = 'HELD_NATIVE_SNAPSHOT'
        RawCimRow = $Context.RawRow
        ParentNativeSnapshot = $parentSnapshot
        NativeWin32Error = $nativeError.NativeErrorCode
        NativeFailure = $NativeFailure.Exception.ToString()
        OriginalErrorRecord = $NativeFailure
        Reason = 'predates held parent generation (advisory, native unavailable)'
        Disposition = 'EXCLUDED_ADVISORY_PREDATES_NATIVE_PARENT_NATIVE_UNAVAILABLE'
    }
}

function Get-CapAdvisoryExclusionDiagnostic {
    param([Parameter(Mandatory)]$Exclusion)
    $errorRecord=$Exclusion.OriginalErrorRecord
    $facts=[ordered]@{
        Pid=$Exclusion.Pid;ParentPid=$Exclusion.ParentPid
        ParentCreationFileTimeUtc=$Exclusion.ParentCreationFileTimeUtc
        ParentExitFileTimeUtc=$Exclusion.ParentExitFileTimeUtc
        CandidateCreationFileTimeUtc=$Exclusion.CandidateCreationFileTimeUtc
        CandidateCreationSource=$Exclusion.CandidateCreationSource
        ParentCreationSource=$Exclusion.ParentCreationSource
        NativeWin32Error=$Exclusion.NativeWin32Error;NativeFailure=$Exclusion.NativeFailure
        Reason=$Exclusion.Reason;Disposition=$Exclusion.Disposition
        CimProcessId=$Exclusion.RawCimRow.ProcessId;CimParentProcessId=$Exclusion.RawCimRow.ParentProcessId
        CimSessionId=$Exclusion.RawCimRow.SessionId;CimCreationDate=$Exclusion.RawCimRow.CreationDate
        CimExecutablePath=$Exclusion.RawCimRow.ExecutablePath;CimCommandLine=$Exclusion.RawCimRow.CommandLine
        errorType=$errorRecord.Exception.GetType().FullName
        fullyQualifiedErrorId=$errorRecord.FullyQualifiedErrorId
        message=$errorRecord.Exception.Message;scriptStackTrace=$errorRecord.ScriptStackTrace
    }
    $truncated=[Collections.Generic.List[object]]::new()
    $omitted=[Collections.Generic.List[object]]::new()
    foreach ($name in @($facts.Keys)) {
        $value=$facts[$name]
        if ($value -is [DateTime] -or $value -is [DateTimeOffset]) {$facts[$name]=$value.ToString('o')}
        elseif ($value -is [string]) {
            if ($value.Length -gt 2048) {
                $facts[$name]=$value.Substring(0,2048)
                $truncated.Add([pscustomobject]@{field=$name;originalCharacters=$value.Length;retainedCharacters=2048})
            }
        } elseif ($null -ne $value -and $value -isnot [int] -and $value -isnot [long] -and
            $value -isnot [uint32] -and $value -isnot [uint64] -and $value -isnot [bool]) {
            $omitted.Add([pscustomobject]@{field=$name;reason='NON_SCALAR_VALUE_NOT_TRAVERSED';type=$value.GetType().FullName})
            $facts[$name]=$null
        }
    }
    $facts.diagnosticCompleteness='BOUNDED_SCALARS_WITH_EXPLICIT_GRAPH_OMISSIONS'
    $facts.omittedGraphs=@('OriginalErrorRecord','OriginalErrorRecord.TargetObject',
        'OriginalErrorRecord.InvocationInfo','OriginalErrorRecord.Exception.Data','Module','Process')
    $facts.omittedFields=@($omitted.ToArray())
    $facts.truncatedFields=@($truncated.ToArray())
    return [pscustomobject]$facts
}

function Get-CapDescendantRefusalDiagnostic {
    param($Context, [Management.Automation.ErrorRecord]$Refusal)
    $facts = [ordered]@{
        ObservedUtc = $Context.ObservedUtc; ParentPid = $Context.ParentPid
        ParentCreationFileTimeUtc = $Context.ParentCreationFileTimeUtc
        CimProcessId = $Context.RawRow.ProcessId; CimParentProcessId = $Context.RawRow.ParentProcessId
        CimSessionId = $Context.RawRow.SessionId; CimCreationDate = $Context.RawRow.CreationDate
        CimExecutablePath = $Context.RawRow.ExecutablePath; CimCommandLine = $Context.RawRow.CommandLine
        errorType = $Refusal.Exception.GetType().FullName; message = $Refusal.Exception.Message
        fullyQualifiedErrorId = $Refusal.FullyQualifiedErrorId; scriptStackTrace = $Refusal.ScriptStackTrace
    }
    foreach ($snapshotName in @('NativeSnapshot', 'ParentNativeSnapshot')) {
        $snapshot = $Context.$snapshotName
        foreach ($name in @('ProcessId', 'CreationFileTimeUtc', 'ExitFileTimeUtc', 'ImagePath', 'IsExited')) {
            $property = if ($null -ne $snapshot) { $snapshot.PSObject.Properties[$name] } else { $null }
            $facts["${snapshotName}_$name"] = if ($null -ne $property) { $property.Value } else { $null }
        }
    }
    $truncated = [Collections.Generic.List[object]]::new()
    $omitted = [Collections.Generic.List[object]]::new()
    foreach ($name in @($facts.Keys)) {
        $value = $facts[$name]
        if ($value -is [DateTime] -or $value -is [DateTimeOffset]) { $facts[$name] = $value.ToString('o') }
        elseif ($value -is [string]) {
            if ($value.Length -gt 2048) {
                $facts[$name] = $value.Substring(0, 2048)
                $truncated.Add([pscustomobject]@{ field = $name; originalCharacters = $value.Length; retainedCharacters = 2048 })
            }
        } elseif ($null -ne $value -and $value -isnot [int] -and $value -isnot [long] -and
            $value -isnot [uint32] -and $value -isnot [uint64] -and $value -isnot [bool]) {
            $omitted.Add([pscustomobject]@{ field = $name; reason = 'NON_SCALAR_VALUE_NOT_TRAVERSED'; type = $value.GetType().FullName })
            $facts[$name] = $null
        }
    }
    $facts.diagnosticCompleteness = 'BOUNDED_SCALARS_WITH_EXPLICIT_GRAPH_OMISSIONS'
    $facts.RawRow = [pscustomobject]@{
        ProcessId = $facts.CimProcessId; ParentProcessId = $facts.CimParentProcessId
        SessionId = $facts.CimSessionId; CreationDate = $facts.CimCreationDate
        ExecutablePath = $facts.CimExecutablePath; CommandLine = $facts.CimCommandLine
    }
    $facts.ErrorRecord = [pscustomobject]@{
        Type = $facts.errorType; Message = $facts.message; FullyQualifiedErrorId = $facts.fullyQualifiedErrorId
        ScriptStackTrace = $facts.scriptStackTrace
    }
    foreach ($snapshotName in @('NativeSnapshot', 'ParentNativeSnapshot')) {
        $record = [ordered]@{}
        foreach ($name in @('ProcessId', 'CreationFileTimeUtc', 'ExitFileTimeUtc', 'ImagePath', 'IsExited')) {
            $record[$name] = $facts["${snapshotName}_$name"]
            $facts.Remove("${snapshotName}_$name")
        }
        $facts[$snapshotName] = if ($null -eq $Context.$snapshotName) { $null } else { [pscustomobject]$record }
    }
    $facts.omittedGraphs = @('OriginalErrorRecord', 'OriginalErrorRecord.TargetObject',
        'OriginalErrorRecord.InvocationInfo', 'OriginalErrorRecord.Exception.Data',
        'NativeSnapshot.NonScalarMembers', 'ParentNativeSnapshot.NonScalarMembers', 'InitialNativeFailure', 'Module', 'Process')
    $facts.omittedFields = @($omitted.ToArray())
    $facts.truncatedFields = @($truncated.ToArray())
    return [pscustomobject]$facts
}

function Write-CapDescendantRefusalDiagnostic {
    param([Exception]$Failure, $Context, [Management.Automation.ErrorRecord]$Refusal)
    try {
        $Context.ErrorRecord = [pscustomobject]@{
            Type = $Refusal.Exception.GetType().FullName; Message = $Refusal.Exception.Message
            Raw = $Refusal.Exception.ToString(); FullyQualifiedErrorId = $Refusal.FullyQualifiedErrorId
            Category = [string]$Refusal.CategoryInfo; ScriptStackTrace = $Refusal.ScriptStackTrace
            ObservedUtc = [DateTimeOffset]::UtcNow.ToString('o')
        }
        $diagnostic = Get-CapDescendantRefusalDiagnostic -Context $Context -Refusal $Refusal
        $json = ConvertTo-Json -InputObject $diagnostic -Depth 6 -Compress
        Write-CapTrace -Command 'CapDescendantRefusal' -Parameters @{ diagnosticJson = $json }
    } catch {
        $secondary = [pscustomobject]@{
            type = $_.Exception.GetType().FullName
            message = $_.Exception.Message.Substring(0, [Math]::Min(1024, $_.Exception.Message.Length))
            disposition = 'PRIMARY_OWNERSHIP_REFUSAL_PRESERVED'
        }
        $Failure.Data['DescendantDiagnosticFailure'] = $secondary
        try {
            [Console]::Error.WriteLine("CAP_DESCENDANT_DIAGNOSTIC_FAILURE type=$($secondary.type) message=$($secondary.message); primary ownership refusal preserved")
        } catch { $Failure.Data['DescendantDiagnosticReportingFailure'] = $_.Exception }
    }
}

function Get-CapOwnedDescendants {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][object[]]$Roots,
        [Parameter(Mandatory)][string]$ZmxPath,
        [Parameter(Mandatory)][string]$CmdPath,
        [Parameter(Mandatory)][string]$ConhostPath,
        [Parameter(Mandatory)][string]$SessionName,
        [Parameter(Mandatory)][string]$CommandMarker,
        [switch]$AllowGraphCodeRoot,
        [switch]$AllowUnmarkedCmd,
        [string[]]$ExactSessionNames = @(),
        [Collections.Generic.List[object]]$OwnedDescendants
    )
    Write-CapTrace -Command $MyInvocation.MyCommand.Name -Parameters $PSBoundParameters


    $known = [Collections.Generic.Dictionary[int, object]]::new()
    foreach ($root in $Roots) { $known[$root.Pid] = $root }
    if ($null -eq $OwnedDescendants) { $OwnedDescendants = [Collections.Generic.List[object]]::new() }
    foreach ($child in $OwnedDescendants) { $known.Add($child.Pid, $child) }
    for ($pass = 0; $pass -lt 8; $pass++) {
        $changed = $false
        $filter = (@($known.Keys | ForEach-Object { "ParentProcessId = $_" }) -join ' OR ')
        $rows = @(Get-CimInstance -ClassName Win32_Process -Filter $filter -ErrorAction Stop)
        foreach ($row in $rows) {
            $pid = [int]$row.ProcessId
            if ($known.ContainsKey($pid) -or -not $known.ContainsKey([int]$row.ParentProcessId)) { continue }
            $parent = $known[[int]$row.ParentProcessId]
            $process = $null
            $retained = $false
            $rawRow = [ordered]@{}
            foreach ($name in @('ProcessId','ParentProcessId','SessionId','CreationDate','ExecutablePath','CommandLine')) {
                $property = $row.PSObject.Properties[$name]
                $rawRow[$name] = if ($null -ne $property) { $property.Value } else { $null }
            }
            $parentCreation = $parent.PSObject.Properties['CreationFileTimeUtc']
            $context = [pscustomobject]@{
                ObservedUtc = [DateTimeOffset]::UtcNow.ToString('o')
                RawRow = [pscustomobject]$rawRow
                ParentPid = $parent.Pid
                ParentCreationFileTimeUtc = if ($null -ne $parentCreation) { $parentCreation.Value } else { $null }
                NativeSnapshot = $null
                ParentNativeSnapshot = $null
                InitialNativeFailure = $null
                ErrorRecord = $null
            }
            $failureCode = 'DescendantNativeIdentityUnavailable'
            try {
                $process = [Diagnostics.Process]::GetProcessById($pid)
                try {
                    $access = Read-CapProcessAccess -Process $process -Role 'descendant' `
                        -CallSite 'Get-CapOwnedDescendants.InitialSnapshot' -ExpectedPid $pid
                } catch {
                    $context.InitialNativeFailure = $_
                    $exclusion = Get-CapAdvisoryOlderExclusion -Parent $parent -Context $context -NativeFailure $_
                    if ($null -eq $exclusion) { throw }
                    $alreadyRecorded = @($script:CapExcludedDescendants | Where-Object {
                        $_.Pid -eq $pid -and $_.ParentPid -eq $parent.Pid -and
                        $_.CandidateCreationFileTimeUtc -eq $exclusion.CandidateCreationFileTimeUtc -and
                        $_.Disposition -ceq $exclusion.Disposition
                    }).Count -gt 0
                    if (-not $alreadyRecorded) {
                        $script:CapExcludedDescendants.Add($exclusion)
                        Write-CapTrace -Command 'CapDescendantAdvisoryExcluded' -Parameters @{
                            diagnosticJson = (Get-CapAdvisoryExclusionDiagnostic -Exclusion $exclusion | ConvertTo-Json -Depth 6 -Compress)
                        }
                    }
                    continue
                }
                $context.NativeSnapshot = Read-CapProcessSnapshot -Process $process -Role 'descendant' `
                    -CallSite 'Get-CapOwnedDescendants.NativeSnapshot' -ExpectedPid $access.Pid
                if ($context.NativeSnapshot.IsExited) {
                    Write-CapTrace -Command 'CapDescendantExited' -Parameters @{
                        diagnosticJson = ($context | ConvertTo-Json -Depth 10 -Compress)
                    }
                    continue
                }
                # A reused advisory parent PID can select an older, unrelated image.
                $failureCode = 'DescendantIdentityMismatch'
                $parentSnapshot = Read-CapProcessSnapshot -Process $parent.Process -Role $parent.Role `
                    -CallSite 'Get-CapOwnedDescendants.ParentSnapshot' -ExpectedPid $parent.Pid
                $context.ParentNativeSnapshot = $parentSnapshot
                $childCreationFileTimeUtc = $context.NativeSnapshot.CreationFileTimeUtc
                $savedParentCreationFileTimeUtc = $context.ParentCreationFileTimeUtc
                if ($childCreationFileTimeUtc -le 0 -or $savedParentCreationFileTimeUtc -isnot [long] -or
                    $savedParentCreationFileTimeUtc -le 0 -or $parentSnapshot.CreationFileTimeUtc -le 0) {
                    throw "Unprovable descendant or held parent creation time for PID $pid; refusing."
                }
                if ($parentSnapshot.CreationFileTimeUtc -ne $savedParentCreationFileTimeUtc -or
                    ($parentSnapshot.ImagePath -and (ConvertTo-CapImagePath $parentSnapshot.ImagePath) -ine
                        (ConvertTo-CapImagePath $parent.ExpectedImagePath))) {
                    throw "Held parent generation changed for PID $($parent.Pid); refusing."
                }
                $parentExitFileTimeUtc = $parentSnapshot.ExitFileTimeUtc
                if ($parentExitFileTimeUtc -lt 0 -or
                    ($parentSnapshot.IsExited -and $parentExitFileTimeUtc -le 0) -or
                    ($parentExitFileTimeUtc -gt 0 -and $parentExitFileTimeUtc -lt $savedParentCreationFileTimeUtc)) {
                    throw "Unprovable held parent exit time for PID $($parent.Pid); refusing."
                }
                $outsideParentLifetime =
                    ($childCreationFileTimeUtc -lt $savedParentCreationFileTimeUtc) -or
                    ($parentExitFileTimeUtc -gt 0 -and $childCreationFileTimeUtc -gt $parentExitFileTimeUtc)
                if ($outsideParentLifetime) {
                    $alreadyRecorded = @($script:CapExcludedDescendants | Where-Object {
                        $_.Pid -eq $pid -and $_.ParentPid -eq $parent.Pid -and
                        $_.CandidateCreationFileTimeUtc -eq $childCreationFileTimeUtc
                    }).Count -gt 0
                    if (-not $alreadyRecorded) {
                        $script:CapExcludedDescendants.Add([pscustomobject]@{
                            Pid = $pid
                            ParentPid = $parent.Pid
                            ParentCreationFileTimeUtc = $savedParentCreationFileTimeUtc
                            ParentExitFileTimeUtc = $parentExitFileTimeUtc
                            CandidateCreationFileTimeUtc = $childCreationFileTimeUtc
                            CandidateImagePath = $context.NativeSnapshot.ImagePath
                            CandidateCommandLineSha256 = if ($rawRow.CommandLine -is [string]) {
                                [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData(
                                    [Text.Encoding]::UTF8.GetBytes($rawRow.CommandLine)))
                            } else { $null }
                            RawCimRow = $context.RawRow
                            NativeSnapshot = $context.NativeSnapshot
                            ParentNativeSnapshot = $parentSnapshot
                            Disposition = 'REJECTED_PARENT_PID_REUSE_NOT_TERMINATED'
                        })
                    }
                    continue
                }
                $nativePath = ConvertTo-CapImagePath $context.NativeSnapshot.ImagePath
                $failureCode = 'DescendantUnrecognizedImage'
                if ($nativePath -ine (ConvertTo-CapImagePath $ZmxPath) -and
                    $nativePath -ine (ConvertTo-CapImagePath $CmdPath) -and
                    $nativePath -ine (ConvertTo-CapImagePath $ConhostPath)) {
                    throw "Unknown live descendant PID $pid image='$nativePath'; refusing."
                }
                $failureCode = 'DescendantMetadataIncomplete'
                if ([string]::IsNullOrWhiteSpace([string]$rawRow.ExecutablePath) -or
                    [string]::IsNullOrWhiteSpace([string]$rawRow.CommandLine) -or
                    $null -eq $rawRow.CreationDate -or $null -eq $rawRow.ParentProcessId -or
                    $null -eq $rawRow.SessionId) {
                    throw "Live descendant PID $pid has incomplete candidate CIM metadata; refusing."
                }
                $failureCode = 'DescendantMetadataMismatch'
                if ((ConvertTo-CapImagePath ([string]$rawRow.ExecutablePath)) -ine $nativePath) {
                    throw "Candidate CIM image differs from held native image for PID $pid; refusing."
                }
                $failureCode = 'DescendantMetadataIncomplete'
                $identity = Get-CapProcessIdentity -Process $process -ExpectedImagePath $nativePath `
                    -Role 'descendant' -ExpectedParentPid $parent.Pid -ExpectedSessionId $parent.SessionId
                $verified = Assert-CapProcessIdentity -Identity $identity
                if ($verified.State -eq 'Exited') { continue }
                $failureCode = 'DescendantIdentityMismatch'
                $meta = $verified.Metadata
                if ($verified.Snapshot.CreationFileTimeUtc -ne $childCreationFileTimeUtc) {
                    throw "Held descendant generation changed for PID $pid; refusing."
                }
                $null = Assert-CapDescendantLifetime `
                    -ParentCreationFileTimeUtc ([long]$parent.CreationFileTimeUtc) `
                    -ChildCreationFileTimeUtc $childCreationFileTimeUtc `
                    -ParentExitFileTimeUtc $parentExitFileTimeUtc
                # CIM selects candidates; held native generations establish ancestry.
                $childAccess = Read-CapProcessAccess -Process $process -Role $identity.Role `
                    -CallSite 'Get-CapOwnedDescendants.ChildParent' -ExpectedPid $identity.Pid
                if ([CapNative]::ParentProcessId($childAccess.Handle, $childAccess.Pid) -ne $parent.Pid -or
                    [CapNative]::SessionId($childAccess.Handle, $childAccess.Pid) -ne $parent.SessionId -or
                    $meta.ParentPid -ne $parent.Pid -or
                    $meta.SessionId -ne $parent.SessionId) {
                    throw "Descendant PID $pid does not match the saved parent generation/session; refusing."
                }
                $imagePath = ConvertTo-CapImagePath -Path ([string]$meta.ImagePath)
                $failureCode = 'DescendantUnrecognizedCommand'
                if ($imagePath -ieq (ConvertTo-CapImagePath -Path $ZmxPath)) {
                    $appClient = $AllowGraphCodeRoot -and (Test-CapGraphAppRootRole -Role $parent.Role)
                    $validParentRole = $parent.Role -eq 'zmx-seed' -or $appClient
                    $sessionMatches = if ($appClient) {
                        Test-CapAppZmxCommand -CommandLine $meta.CommandLine -ZmxPath $ZmxPath `
                            -SessionPrefix $SessionName -ExactSessionNames $ExactSessionNames
                    } elseif ($ExactSessionNames.Count -gt 0) {
                        Test-CapDSessionCommand -CommandLine $meta.CommandLine -SessionNames $ExactSessionNames
                    } else { $meta.CommandLine -like "*$SessionName*" }
                    if (-not $validParentRole -or -not $sessionMatches) {
                        throw "Unrecognized live zmx child PID $pid; refusing."
                    }
                    $identity.Role = if ($appClient) { 'zmx-client' } else { 'zmx-daemon' }
                } elseif ($imagePath -ieq (ConvertTo-CapImagePath -Path $CmdPath)) {
                    $dSeed = $SessionName -cin @('graphcode-33333333-3333-4333-8333-333333333333','graphcode-44444444-4444-4444-8444-444444444444')
                    $expectedMarker = if ($dSeed -or $ExactSessionNames.Count -gt 0) {'D_OFFLINE_QUICKCHAT_FIXTURE'} else {$CommandMarker}
                    $commandMatches = $expectedMarker -and $meta.CommandLine -like "*$expectedMarker*"
                    if ($parent.Role -notin @('zmx-daemon', 'offline-cmd-peer') -or
                        (-not $commandMatches -and (-not $AllowUnmarkedCmd -or $dSeed -or $ExactSessionNames.Count -gt 0))) {
                        throw "Unrecognized live cmd child PID $pid; refusing."
                    }
                    $identity.Role = 'offline-cmd-peer'
                } elseif ($imagePath -ieq (ConvertTo-CapImagePath -Path $ConhostPath)) {
                    $commandLine = $meta.CommandLine.Trim()
                    if ($commandLine.StartsWith('\??\', [StringComparison]::OrdinalIgnoreCase)) {
                        $commandLine = $commandLine.Substring(4)
                    } elseif ($commandLine.StartsWith('\\?\', [StringComparison]::OrdinalIgnoreCase)) {
                        $commandLine = $commandLine.Substring(4)
                    }
                    $commandParts = @($commandLine -split '\s+')
                    $knownConhostCommand = $false
                    if ($commandParts.Count -eq 2) {
                        $knownConhostCommand =
                            ((ConvertTo-CapImagePath -Path $commandParts[0]) -ieq (ConvertTo-CapImagePath -Path $ConhostPath)) -and
                            ($commandParts[1] -match '^0x[0-9a-fA-F]+$')
                    } elseif ($commandParts.Count -eq 10) {
                        $knownConhostCommand =
                            ((ConvertTo-CapImagePath -Path $commandParts[0]) -ieq (ConvertTo-CapImagePath -Path $ConhostPath)) -and
                            ($commandParts[1] -ceq '--headless') -and
                            ($commandParts[2] -ceq '--width') -and
                            ($commandParts[3] -match '^[1-9][0-9]*$') -and
                            ($commandParts[4] -ceq '--height') -and
                            ($commandParts[5] -match '^[1-9][0-9]*$') -and
                            ($commandParts[6] -ceq '--signal') -and
                            ($commandParts[7] -match '^0x[0-9a-fA-F]+$') -and
                            ($commandParts[8] -ceq '--server') -and
                            ($commandParts[9] -match '^0x[0-9a-fA-F]+$')
                    }
                    $validConhostParent = $parent.Role -in @('zmx-daemon', 'zmx-client') -or
                        ($AllowUnmarkedCmd -and $parent.Role -eq 'offline-cmd-peer')
                    if (-not $validConhostParent -or -not $knownConhostCommand) {
                        throw "Unrecognized live ConPTY conhost child PID $pid; refusing."
                    }
                    $identity.Role = 'conpty-conhost'
                } else {
                    throw "Unknown live descendant PID $pid image='$($meta.ImagePath)'; refusing."
                }
                $known[$pid] = $identity
                $OwnedDescendants.Add($identity)
                $retained = $true
                $changed = $true
            } catch {
                $refusal = $_
                $failure = [InvalidOperationException]::new("${failureCode}: $($_.Exception.Message)", $_.Exception)
                $failure.Data['CapCaptureCode'] = $failureCode
                $failure.Data['CandidateContext'] = $context
                $failure.Data['OriginalErrorRecord'] = $_
                $failure.Data['RawCimRow'] = $row
                Write-CapDescendantRefusalDiagnostic -Failure $failure -Context $context -Refusal $refusal
                throw $failure
            } finally {
                if (-not $retained -and $null -ne $process) { $process.Dispose() }
            }
        }
        if (-not $changed) { break }
    }
    return @($OwnedDescendants.ToArray())
}

function Test-CapPipeUnserved {
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$PipeName)
    Write-CapTrace -Command $MyInvocation.MyCommand.Name -Parameters $PSBoundParameters


    $errorCode = [CapNative]::ProbePipe($PipeName, 200)
    if ($errorCode -eq 2) { return [pscustomobject]@{ PipeName = $PipeName; Unserved = $true; Win32Error = $errorCode } }
    if ($errorCode -eq 0) { throw "Unique pipe '$PipeName' unexpectedly has a server." }
    throw "Pipe '$PipeName' probe is ambiguous or failed with Win32 error $errorCode."
}

function Get-CapNativeBindingDeclarations {
    $types = @([CapNative], [CapUiaGateState], [CapProcessJob])
    $declarations = [Collections.Generic.List[object]]::new()
    foreach ($type in $types) {
        foreach ($method in $type.GetMethods([Reflection.BindingFlags]'Static,Public,NonPublic')) {
            $import = $method.GetCustomAttributes([Runtime.InteropServices.DllImportAttribute], $false) |
                Select-Object -First 1
            if ($null -eq $import) { continue }
            $parameters = @($method.GetParameters() | ForEach-Object { $_.ParameterType.FullName })
            $declarations.Add([pscustomobject]@{
                Name = "$($type.FullName).$($method.Name)($($parameters -join ','))"
                Method = $method
                Import = $import
            })
        }
    }
    return @($declarations.ToArray())
}

function Get-CapRequiredNativeBindingNames {
    [CmdletBinding()]
    param()
    foreach ($declaration in Get-CapNativeBindingDeclarations) { $declaration.Name }
}

function Test-CapNativeBindings {
    [CmdletBinding()]
    param()
    Write-CapTrace -Command $MyInvocation.MyCommand.Name -Parameters $PSBoundParameters

    $bindings = [Collections.Generic.List[object]]::new()
    foreach ($declaration in Get-CapNativeBindingDeclarations) {
        $method = $declaration.Method
        $import = $declaration.Import
        $libraryHandle = [IntPtr]::Zero
        try {
            $libraryHandle = [Runtime.InteropServices.NativeLibrary]::Load($import.Value)
            $entryPoint = if ([string]::IsNullOrWhiteSpace($import.EntryPoint)) { $method.Name } else { $import.EntryPoint }
            $candidates = [Collections.Generic.List[string]]::new()
            if (-not $import.ExactSpelling) {
                switch ($import.CharSet) {
                    ([Runtime.InteropServices.CharSet]::Unicode) { $candidates.Add($entryPoint + 'W') }
                    ([Runtime.InteropServices.CharSet]::Auto) { $candidates.Add($entryPoint + 'W') }
                    default { $candidates.Add($entryPoint + 'A') }
                }
            }
            $candidates.Add($entryPoint)
            $resolvedEntryPoint = $null
            foreach ($candidate in $candidates) {
                $address = [IntPtr]::Zero
                if ([Runtime.InteropServices.NativeLibrary]::TryGetExport($libraryHandle, $candidate, [ref]$address) -and
                    $address -ne [IntPtr]::Zero) {
                    $resolvedEntryPoint = $candidate
                    break
                }
            }
            if ($null -eq $resolvedEntryPoint) {
                throw "Native export '$entryPoint' (candidates=$($candidates -join ', ')) is missing from '$($import.Value)' for $($method.DeclaringType.FullName)."
            }
            $bindings.Add([pscustomobject]@{ Name = $declaration.Name; Type = $method.DeclaringType.FullName
                Method = $method.Name; Library = $import.Value; EntryPoint = $resolvedEntryPoint })
        } finally {
            if ($libraryHandle -ne [IntPtr]::Zero) { [Runtime.InteropServices.NativeLibrary]::Free($libraryHandle) }
        }
    }
    if ($bindings.Count -eq 0) { throw 'No native P/Invoke bindings were inspected.' }
    return @($bindings)
}

function Test-CapFixtureIsolation {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$Root,
        [Parameter(Mandatory)][ValidatePattern('^[A-Za-z0-9_-]{1,64}$')][string]$Namespace
    )
    Write-CapTrace -Command $MyInvocation.MyCommand.Name -Parameters $PSBoundParameters


    $rootFull = [IO.Path]::GetFullPath($Root).TrimEnd('\')
    $phaseRoots = @()
    foreach ($phase in @('before', 'after')) {
        $phaseRoot = Join-Path $rootFull "preflight\$Namespace\phases\$phase"
        $phaseRoots += [IO.Path]::GetFullPath($phaseRoot)
        foreach ($name in @('support', 'local', 'temp', 'tmp', 'profile', 'zmx')) {
            $path = Join-Path $phaseRoot $name
            $full = [IO.Path]::GetFullPath($path)
            if (-not $full.StartsWith($rootFull + '\', [StringComparison]::OrdinalIgnoreCase)) { throw "Fixture path escapes cap root: $full" }
            if ($full -match '\\(ia|ib|ic|id|ie)(\\|$)' -or $full -match '\\gcia(\\|$)') { throw "Foreign lane/runtime path found: $full" }
            New-Item -ItemType Directory -Path $full -Force | Out-Null
        }
    }
    if ($phaseRoots[0] -ieq $phaseRoots[1]) { throw 'Before/after fixture roots are not isolated.' }
    $supportBefore = Join-Path $phaseRoots[0] 'support'
    $supportAfter = Join-Path $phaseRoots[1] 'support'
    [IO.File]::WriteAllText((Join-Path $supportBefore 'onboarding-seen'), '1', [Text.UTF8Encoding]::new($false))
    [IO.File]::WriteAllText((Join-Path $supportAfter 'onboarding-seen'), '1', [Text.UTF8Encoding]::new($false))
    return [pscustomobject]@{
        Root = $rootFull
        BeforeRoot = $phaseRoots[0]
        AfterRoot = $phaseRoots[1]
        BeforeSupport = $supportBefore
        AfterSupport = $supportAfter
        SupportFilesDistinct = ((Join-Path $supportBefore 'onboarding-seen') -ine (Join-Path $supportAfter 'onboarding-seen'))
        SharedFixturePath = Join-Path $rootFull 'fixtures\fixture.json'
        SharedFixtureSha256 = (Get-FileHash -Algorithm SHA256 -LiteralPath (Join-Path $rootFull 'fixtures\fixture.json')).Hash
    }
}

function Assert-CapDataRecord {
    param([Parameter(Mandatory)]$Value, [Parameter(Mandatory)][hashtable]$Fields,
        [Parameter(Mandatory)][string]$Label)
    if ($Value -isnot [pscustomobject]) { throw "$Label must be a complete typed object." }
    foreach ($name in $Fields.Keys) {
        $property = $Value.PSObject.Properties[$name]
        if ($null -eq $property -or $null -eq $property.Value -or
            -not $Fields[$name].IsInstanceOfType($property.Value) -or
            ($property.Value -is [string] -and [string]::IsNullOrWhiteSpace($property.Value))) {
            throw "$Label requires a non-null $($Fields[$name].Name) field '$name'."
        }
    }
}

function Get-CapMatchedSceneNames {
    return @('s-goal-unwired-selected','s-goal-unwired-unselected','s-main-cycle-selected','s-main-cycle-unselected',
        's-main-stopped-reclaim','s-goal-done-reclaim','s-tabs-goal-needs-you','s-tabs-loop-running',
        's-tabs-backend-idle','s-tabs-agent-unknown','s-tabs-two-agent-selected','s-tabs-two-shell-selected',
        's-tabs-split-right-focused','s-tabs-many-first','s-tabs-overflow-last','s-tabs-hover-close',
        's-tabs-last-guard','s-restart-confirmed')
}

function Get-CapMatchedFocusedSceneNames {
    param(
        [ValidateSet('TerminalChrome','PostFixCards','PostFixCardsUnselected')]
        [string]$Profile = 'TerminalChrome'
    )
    if ($Profile -ceq 'PostFixCardsUnselected') {
        return @('s-goal-unwired-unselected','s-main-cycle-unselected')
    }
    if ($Profile -ceq 'PostFixCards') {
        return @('s-goal-unwired-unselected','s-goal-unwired-selected',
            's-main-cycle-unselected','s-main-cycle-selected')
    }
    return @('s-tabs-agent-unknown','s-tabs-backend-idle','s-tabs-goal-needs-you','s-tabs-loop-running',
        's-tabs-two-agent-selected','s-tabs-two-shell-selected','s-tabs-split-right-focused',
        's-tabs-many-first','s-tabs-overflow-last','s-tabs-hover-close','s-tabs-last-guard')
}

function Get-CapMatchedFocusedClassification {
    param(
        [ValidateSet('TerminalChrome','PostFixCards','PostFixCardsUnselected')]
        [string]$Profile = 'TerminalChrome'
    )
    if ($Profile -ceq 'PostFixCardsUnselected') { return 'POSTFIX_CARD_UNSELECTED_FOCUSED_VALIDATION_V1' }
    if ($Profile -ceq 'PostFixCards') { return 'POSTFIX_CARD_PARITY_FOCUSED_VALIDATION_V1' }
    return 'F2_TERMINAL_CHROME_FOCUSED_VALIDATION_V2'
}

function Get-CapMatchedCapturePlan {
    param([Parameter(Mandatory)]$Job)
    if (-not $Job.PSObject.Properties['focusedCapture']) {
        return [pscustomobject]@{
            phases=@('before','after')
            sceneNames=@((Get-CapMatchedSceneNames)[0..16])
            includeRestart=$true
            executionMode='LIVE_CAPTURE'
            evidenceClassification=$(if ($Job.sceneAdapter -ceq 'S_MATCHED_V12_DPI_V1') {
                'C8R_RDP_DPI192_QUALIFIED'
            } else { $null })
            officialParityEvidence=$null
        }
    }
    $focused=$Job.focusedCapture
    Assert-CapDataRecord $focused @{schemaVersion=[long];phases=[array];sceneNames=[array]
        evidenceClassification=[string];officialParityEvidence=[bool]} 'Focused matched capture'
    $profileProperty=$focused.PSObject.Properties['profile']
    $profile=if ($profileProperty) {[string]$profileProperty.Value} else {'TerminalChrome'}
    if ($profile -cnotin @('TerminalChrome','PostFixCards','PostFixCardsUnselected')) {
        throw 'Focused matched capture profile differs.'
    }
    $expected=Get-CapMatchedFocusedSceneNames -Profile $profile
    $classification=Get-CapMatchedFocusedClassification -Profile $profile
    if ($focused.schemaVersion -ne 1 -or ($focused.phases -join ',') -cne 'after' -or
        ($focused.sceneNames -join ',') -cne ($expected -join ',') -or
        @($focused.sceneNames | Sort-Object -Unique).Count -ne $expected.Count -or
        $focused.evidenceClassification -cne $classification -or
        $focused.officialParityEvidence -cne $false -or
        $Job.sceneAdapter -cne 'S_MATCHED_V12_DPI_V1') {
        throw 'Focused matched capture phases, scenes, classification or non-parity status differ.'
    }
    return [pscustomobject]@{
        phases=@('after')
        sceneNames=@($expected)
        includeRestart=$false
        executionMode='FOCUSED_LIVE_CAPTURE'
        profile=$profile
        evidenceClassification=$classification
        officialParityEvidence=$false
    }
}

function Test-CapFunctionalWireJob {
    param([Parameter(Mandatory)]$Job,[string]$Group='WireCompletion')
    $enabled=$Job.PSObject.Properties['functionalWireOnly'] -and $Job.functionalWireOnly -ceq $true
    $adapter=if ($Job.PSObject.Properties['sceneAdapter']) {$Job.sceneAdapter} else {''}
    if (-not $enabled -and $adapter -cne 'S_FUNCTIONAL_W1_V1') {return $false}
    if (-not $enabled -or $adapter -cne 'S_FUNCTIONAL_W1_V1' -or $Group -cne 'WireCompletion') {
        throw 'Functional Wire opt-in permits only W1/WireCompletion.'
    }
    Assert-CapDataRecord $Job.functionalWireContract @{schemaVersion=[long];scene=[string]
        windowSourcePath=[string];windowSourceSha256=[string];placement=[string]
        preferredLogicalClientWH=[array];pngAllowed=[bool];visualParityClaimed=[bool]
        applicationSourceTree=[string]} 'Functional Wire contract'
    $contract=$Job.functionalWireContract
    if ($contract.schemaVersion -ne 1 -or $contract.scene -cne 's-goal-unwired-unselected' -or
        $contract.placement -cne 'MEASURED_OWNED_WINDOW_FIT_WORKAREA' -or
        ($contract.preferredLogicalClientWH -join ',') -cne '1280,720' -or
        $contract.pngAllowed -cne $false -or $contract.visualParityClaimed -cne $false -or
        $contract.windowSourceSha256 -cnotmatch '^[A-F0-9]{64}$' -or
        $Job.head -cnotmatch '^[a-f0-9]{40}$' -or $Job.binaries.after.source -cne $Job.head -or
        $Job.binaries.after.binaryBuiltAtSource -cnotmatch '^[a-f0-9]{40}$' -or
        $contract.applicationSourceTree -cnotmatch '^[a-f0-9]{40}$') {
        throw 'Functional Wire contract/source/no-image boundary differs.'
    }
    return $true
}

function Get-CapFunctionalWireStatePlan {
    param([Parameter(Mandatory)]$WireBinding,[Parameter(Mandatory)][string]$SourceHead,
        [Parameter(Mandatory)][string]$WorkerSha256,[Parameter(Mandatory)][string]$StubSha256)
    return [pscustomobject][ordered]@{
        schemaVersion=1L
        evidenceMode='FRESH_OWNED_W1_STATE_PLAN_NOT_RUNTIME_EVIDENCE'
        sourceHead=$SourceHead
        workerSha256=$WorkerSha256
        stubDaemonSha256=$StubSha256
        wireBinding=$WireBinding
        expectedBefore=[pscustomobject]@{cards=2L;edges=0L;sourceTitle='Wire source';targetTitle='Wire target'}
        requiredOutcome='OWNED_LOCKED_EXACT_ENDPOINTS_BEFORE_CREATE_AND_CORRELATED_APPLIED_EDGE'
        imageEvidence=$false
        visualParityClaimed=$false
    }
}

function Get-CapFunctionalWirePlacement {
    param([Parameter(Mandatory)]$Identity,[Parameter(Mandatory)]$Metrics,
        [Parameter(Mandatory)][int[]]$WorkArea)
    if ($Identity.measurement -cne 'REQUIRED_AT_OWNED_WINDOW_STARTUP' -or
        (Get-FileHash -LiteralPath $Identity.sourcePath -Algorithm SHA256).Hash -cne $Identity.sourceSha256 -or
        $WorkArea.Count -ne 4 -or $WorkArea[2] -le $WorkArea[0] -or $WorkArea[3] -le $WorkArea[1]) {
        throw 'Functional Wire source/work-area measurement differs.'
    }
    $sourceIdentity=Get-CapGraphCodeWindowIdentity -SourceText ([IO.File]::ReadAllText($Identity.sourcePath)) `
        -SourceCommit $Identity.sourceCommit -ExpectedDpi $Metrics.Dpi -LogicalClientWH @(96,96)
    $null=Assert-CapDpiWindowIdentity -Metrics $Metrics -Identity $sourceIdentity -Initial
    $frame=@(($sourceIdentity.expectedAdjustedOuterWH[0]-$Metrics.Dpi),
        ($sourceIdentity.expectedAdjustedOuterWH[1]-$Metrics.Dpi))
    $client=@(
        [long][Math]::Min([Math]::Round(1280.0*$Metrics.Dpi/96),$WorkArea[2]-$WorkArea[0]-$frame[0]),
        [long][Math]::Min([Math]::Round(720.0*$Metrics.Dpi/96),$WorkArea[3]-$WorkArea[1]-$frame[1]))
    if ($client[0] -le 0 -or $client[1] -le 0) {throw 'Functional Wire window cannot fit measured work area.'}
    $outer=@(($client[0]+$frame[0]),($client[1]+$frame[1]))
    $left=[long]($WorkArea[0]+[Math]::Floor(($WorkArea[2]-$WorkArea[0]-$outer[0])/2))
    $top=[long]($WorkArea[1]+[Math]::Floor(($WorkArea[3]-$WorkArea[1]-$outer[1])/2))
    $sourceIdentity.expectedPhysicalClientWH=$client
    $sourceIdentity.expectedAdjustedOuterWH=$outer
    return [pscustomobject]@{
        evidenceMode='MEASURED_OWNED_WINDOW_DPI_AND_WORKAREA_NOT_VISUAL_PARITY'
        Identity=$sourceIdentity;InitialMetrics=$Metrics;WorkArea=@($WorkArea)
        Geometry=[pscustomobject]@{OuterBounds=@($left,$top,($left+$outer[0]),($top+$outer[1]))
            OuterWH=$outer;PhysicalClientWH=$client;Dpi=[long]$Metrics.Dpi}
    }
}

function Get-CapActionWindowBindings {
    param([Parameter(Mandatory)]$Job,
        [Parameter(Mandatory)][ValidateSet('WireCompletion','TerminalActions','FinalBoundedActions',IgnoreCase=$false)][string]$Group)
    if (Test-CapFunctionalWireJob -Job $Job -Group $Group) {
        return [pscustomobject]@{
            actionPhase='wire-completion';capturePhase='after'
            sceneNames=@('s-goal-unwired-unselected');actionIds=@('W1');sourceCommit=$Job.head
            identity=[pscustomobject]@{sourceContract='GRAPHCODE_MAIN_WINDOW_V1';sourceCommit=$Job.head
                sourcePath=$Job.functionalWireContract.windowSourcePath
                sourceSha256=$Job.functionalWireContract.windowSourceSha256
                measurement='REQUIRED_AT_OWNED_WINDOW_STARTUP'}
        }
    }
    if ($Job.sceneAdapter -cne 'S_MATCHED_V12_DPI_V1') {
        throw 'Action window binding requires the matched DPI adapter.'
    }
    $property=$Job.captureContract.windowIdentities.PSObject.Properties['after']
    if (-not $property -or $null -eq $property.Value) {throw 'Action capture phase identity is missing: after.'}
    $identity=$property.Value
    Assert-CapDataRecord $identity @{
        sourceContract=[string];sourceCommit=[string];expectedWindowDpi=[long];requestedOuterWH=[array]
        expectedInitialClientWH=[array];expectedInitialOuterWH=[array]
        expectedPhysicalClientWH=[array];expectedAdjustedOuterWH=[array]
        windowStyleForAdjustment=[long];windowExStyleForAdjustment=[long];expectedRuntimeWindowStyle=[long]
        expectedRuntimeWindowExStyle=[long];hasMenu=[bool];geometryDerivation=[string]
    } 'Action source window identity'
    if ($identity.sourceContract -cne 'GRAPHCODE_MAIN_WINDOW_V1' -or
        $identity.sourceCommit -cnotmatch '^[a-f0-9]{40}$' -or
        $identity.sourceCommit -cne $Job.head -or
        $identity.sourceCommit -cne $Job.binaries.after.source -or
        $identity.sourceCommit -cne $Job.binaries.after.binaryBuiltAtSource -or
        $identity.expectedWindowDpi -ne $Job.captureContract.expectedWindowDpi) {
        throw 'Action source window identity differs from the capture job/binary.'
    }
    $specifications=@()
    if ($Group -cin @('WireCompletion','FinalBoundedActions')) {
        $specifications+= [pscustomobject]@{actionPhase='wire-completion'
            sceneNames=@('s-goal-unwired-unselected');actionIds=@('W1')}
    }
    if ($Group -ceq 'FinalBoundedActions') {
        $specifications+= [pscustomobject]@{actionPhase='after'
            sceneNames=@('s-tabs-two-agent-selected','s-tabs-split-right-focused','s-tabs-last-guard',
                's-tabs-many-first','s-tabs-hover-close');actionIds=@('W2','W3','W4','W5','W6')}
    } elseif ($Group -ceq 'TerminalActions') {
        $specifications+= [pscustomobject]@{actionPhase='after'
            sceneNames=@(Get-CapMatchedFocusedSceneNames -Profile TerminalChrome)
            actionIds=@('terminal-actions')}
    }
    foreach ($specification in $specifications) {
        [pscustomobject][ordered]@{
            actionPhase=$specification.actionPhase
            capturePhase='after'
            sceneNames=@($specification.sceneNames)
            actionIds=@($specification.actionIds)
            sourceCommit=$identity.sourceCommit
            identity=$identity
        }
    }
}

function Assert-CapActionWindowBindings {
    param([Parameter(Mandatory)]$Job,[Parameter(Mandatory)]$Plan)
    $expected=@(Get-CapActionWindowBindings -Job $Job -Group $Plan.group)
    $property=$Plan.PSObject.Properties['actionWindowBindings']
    if (-not $property -or $null -eq $property.Value -or
        -not [Text.Json.Nodes.JsonNode]::DeepEquals(
            [Text.Json.Nodes.JsonNode]::Parse((ConvertTo-Json -InputObject @($property.Value) -Depth 30 -Compress)),
            [Text.Json.Nodes.JsonNode]::Parse((ConvertTo-Json -InputObject $expected -Depth 30 -Compress)))) {
        throw 'Action phase/capture phase/scene/action/source window binding differs.'
    }
    $scenes=@($expected | ForEach-Object {$_.sceneNames})
    if (($Plan.expectedScenes -join ',') -cne ($scenes -join ',')) {
        throw 'Action window binding scene inventory differs.'
    }
    return $expected
}

function Assert-CapFocusedPrelaunchPaths {
    param([Parameter(Mandatory)][string]$Root,[Parameter(Mandatory)]$Paths)
    Assert-CapDataRecord $Paths @{outputDirectory=[string];runDirectory=[string]
        processJournalPath=[string];authorizationPath=[string];jobPath=[string]
        preflightPath=[string];authorityPath=[string]} 'Focused prelaunch paths'
    $resolved=[ordered]@{}
    foreach ($name in @('outputDirectory','runDirectory','processJournalPath','authorizationPath',
        'jobPath','preflightPath','authorityPath')) {
        $path=[string]$Paths.$name
        if ([string]::IsNullOrWhiteSpace($path)) {throw "Focused prelaunch path is null: $name."}
        try {$resolved[$name]=Assert-CapArtifactPath -Root $Root -Path $path}
        catch {throw "Focused prelaunch path is invalid: $name. $($_.Exception.Message)"}
    }
    foreach ($name in @('outputDirectory','runDirectory','processJournalPath')) {
        if (-not (Test-Path -LiteralPath $resolved[$name] -PathType Container)) {
            throw "Focused prelaunch directory is missing: $name."
        }
    }
    foreach ($name in @('authorizationPath','jobPath','preflightPath','authorityPath')) {
        if (-not (Test-Path -LiteralPath $resolved[$name] -PathType Leaf)) {
            throw "Focused prelaunch file is missing: $name."
        }
    }
    return [pscustomobject]$resolved
}

function Assert-CapMatchedFixture {
    param([Parameter(Mandatory)]$Fixture,[Parameter(Mandatory)][string]$ProjectRoot)
    Assert-CapDataRecord $Fixture @{schemaVersion=[long];sceneAdapter=[string];macSource=[string]
        fixtureUtc=[string];graphs=[array];states=[array];worktrees=[array]} 'Matched fixture'
    $canonicalPath=Join-Path $PSScriptRoot 'fixtures\matched-v12.json'
    $canonical=[IO.File]::ReadAllText($canonicalPath).Replace('C:\\fixture',
        (($ProjectRoot | ConvertTo-Json -Compress).Trim('"')))
    if (-not [Text.Json.Nodes.JsonNode]::DeepEquals(
        [Text.Json.Nodes.JsonNode]::Parse(($Fixture | ConvertTo-Json -Depth 40 -Compress)),
        [Text.Json.Nodes.JsonNode]::Parse($canonical))) {
        throw 'Matched fixture identity, type, wiring, selection, attention reason, resolution or worktree facts differ.'
    }
    $utc=ConvertTo-CapUtcInstant $Fixture.fixtureUtc 'Matched fixture UTC'
    $referenceSeconds=($utc-[DateTime]::new(2001,1,1,0,0,0,[DateTimeKind]::Utc)).TotalSeconds
    $graph=$Fixture.graphs[0]
    if ($graph.project.lastOpenedAt -isnot [ValueType] -or
        [Math]::Abs([double]$graph.project.lastOpenedAt-$referenceSeconds) -gt 0.001) {
        throw 'Matched fixture ProjectRef must preserve numeric Swift-reference lastOpenedAt.'
    }
    foreach ($state in $Fixture.states) {
        $incoming=@($graph.edges | Where-Object {$_.to -ceq $state.nodeId -and $_.blocksTarget})
        $outgoing=@($graph.edges | Where-Object {$_.from -ceq $state.nodeId -and $_.blocksTarget})
        $touching=@($graph.edges | Where-Object {$_.to -ceq $state.nodeId -or $_.from -ceq $state.nodeId})
        $valid=switch ($state.wiring) {
            'unwired' {$touching.Count -eq 0}
            'entry' {$incoming.Count -eq 0 -and $outgoing.Count -gt 0}
            'interior' {$incoming.Count -gt 0}
            'closed-handoff-cycle' {$incoming.Count -eq 1 -and $outgoing.Count -eq 1 -and
                $incoming[0].from -ceq $outgoing[0].to}
            default {$false}
        }
        if (-not $valid) {throw "Matched fixture topology does not establish declared wiring for $($state.scene)."}
    }
    return [pscustomobject]@{states=@($Fixture.states);nodes=$Fixture.graphs[0].nodes.Count
        macSource=$Fixture.macSource;mode='TYPED_WIRE_FIXTURE_NOT_RENDERED_PARITY'
        g11='ASSESSABLE_SOURCE_CAPABILITY_NOT_RUNTIME_VALIDATED'}
}

function Get-CapMatchedAutomationId {
    param([Parameter(Mandatory)][string]$Identity)
    $kind=($Identity -split ':',2)[0]
    [bigint]$hash=1469598103934665603
    foreach ($value in [Text.Encoding]::UTF8.GetBytes($Identity)) {
        $hash=(($hash -bxor [bigint]$value)*1099511628211) -band [bigint]::Parse('18446744073709551615')
    }
    $prefix=if ($kind -cin @('project-card','overview-card')) {'canvas-card'} else {$kind}
    $rowKey=($hash -band [bigint]::Parse('1152921504606846975')) -bor [bigint]::Parse('1152921504606846976')
    return "$prefix-$rowKey"
}

function Get-CapMatchedBackendSource {
    return @'
#include <windows.h>
#include <stdio.h>
int main(void) {
    puts("GraphCode offline capture fixture; not an AI agent");
    fflush(stdout);
    Sleep(INFINITE);
    return 0;
}
'@
}

function Get-CapMatchedVisibleTabIndexes {
    param(
        [Parameter(Mandatory)][object[]]$Rows,
        [Parameter(Mandatory)][ValidateRange(1, 12)][int]$TotalTabs
    )
    $indexById = @{}
    foreach ($index in 0..($TotalTabs - 1)) {
        $id = Get-CapMatchedAutomationId "workspace-tab:$index"
        if ($indexById.ContainsKey($id)) { throw 'Matched tabs stable identities collide.' }
        $indexById[$id] = $index
    }
    $visible = [Collections.Generic.List[int]]::new()
    $seen = [Collections.Generic.HashSet[int]]::new()
    foreach ($row in @($Rows | Where-Object AutomationId -CMatch '^workspace-tab-[0-9]+$')) {
        $id = [string]$row.AutomationId
        if (-not $indexById.ContainsKey($id)) {
            throw 'Matched tabs roster contains hidden, duplicate or foreign tab identities.'
        }
        $index = [int]$indexById[$id]
        if (-not $seen.Add($index)) {
            throw 'Matched tabs roster contains hidden, duplicate or foreign tab identities.'
        }
        $visible.Add($index)
    }
    if ($visible.Count -eq 0) { throw 'Matched tabs have no visible stable identities.' }
    $ordered = @($visible | Sort-Object)
    for ($position = 1; $position -lt $ordered.Count; $position++) {
        if ($ordered[$position] -ne $ordered[$position - 1] + 1) {
            throw 'Matched tabs visible overflow window is not contiguous.'
        }
    }
    return $ordered
}

function Get-CapMatchedTabObservation {
    param([Parameter(Mandatory)][object[]]$Rows,[Parameter(Mandatory)][int]$ExpectedProcessId,
        [Parameter(Mandatory)][int]$TotalTabs,[Parameter(Mandatory)][int]$SelectedTab,
        [Parameter(Mandatory)][string]$AgentTitle,[int[]]$VisibleIndexes,
        [Parameter(Mandatory)][ValidatePattern('^[a-f0-9]{40}$')][string]$SourceCommit,
        [Parameter(Mandatory)][long]$ExpectedDpi,[Parameter(Mandatory)][long]$DpiBase)
    $visibilityDerived = -not $PSBoundParameters.ContainsKey('VisibleIndexes')
    if ($visibilityDerived) {
        $VisibleIndexes = @(Get-CapMatchedVisibleTabIndexes -Rows $Rows -TotalTabs $TotalTabs)
    }
    if ($TotalTabs -lt 1 -or $SelectedTab -lt 0 -or $SelectedTab -ge $TotalTabs -or
        $VisibleIndexes.Count -lt 1 -or $SelectedTab -notin $VisibleIndexes -or
        @($VisibleIndexes | Sort-Object -Unique).Count -ne $VisibleIndexes.Count) {throw 'Matched tabs invalid declared topology.'}
    if ($ExpectedDpi -le 0 -or $DpiBase -le 0) {throw 'Matched tabs require a positive DPI geometry contract.'}
    $expectedCloseWidth=[long][Math]::Truncate((24L*$ExpectedDpi+[Math]::Truncate($DpiBase/2))/$DpiBase)
    foreach ($row in $Rows) {
        if ($row.ProcessId -isnot [long] -or $row.ProcessId -ne $ExpectedProcessId -or
            $row.ParentAutomationId -cne 'graph' -or $row.IsOffscreen -isnot [bool] -or $row.IsOffscreen -or
            $row.Bounds -isnot [array] -or $row.Bounds.Count -ne 4 -or
            $row.Bounds[2] -le $row.Bounds[0] -or $row.Bounds[3] -le $row.Bounds[1]) {
            throw 'Matched tabs require bounded direct children of the owned Graph fragment.'
        }
    }
    $expected=[Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
    $observed=[Collections.Generic.List[object]]::new()
    foreach ($index in $VisibleIndexes) {
        $id=Get-CapMatchedAutomationId "workspace-tab:$index"
        $closeId=Get-CapMatchedAutomationId "workspace-tab-close:$index"
        $null=$expected.Add($id);$null=$expected.Add($closeId)
        $tabs=@($Rows | Where-Object AutomationId -CEQ $id)
        $closes=@($Rows | Where-Object AutomationId -CEQ $closeId)
        $title=if ($index -eq 0) {$AgentTitle} else {'Shell'}
        if ($tabs.Count -ne 1 -or $closes.Count -ne 1 -or $tabs[0].Name -cne $title -or
            $tabs[0].Selected -isnot [bool] -or $tabs[0].Selected -ne ($index -eq $SelectedTab) -or
            $closes[0].Name -cne 'Close tab' -or $closes[0].IsEnabled -isnot [bool] -or
            -not $closes[0].IsEnabled) {throw 'Matched tabs identity, name, selection or last-tab guard differs.'}
        $tab=$tabs[0].Bounds;$close=$closes[0].Bounds
        $expectedCloseLeft=$tab[2]-$expectedCloseWidth
        if ($expectedCloseLeft -lt $tab[0] -or $close[0] -ne $expectedCloseLeft -or
            $close[1] -ne $tab[1] -or $close[2] -ne $tab[2] -or $close[3] -ne $tab[3]) {
            throw 'Matched tabs close bounds escape their exact tab.'
        }
        $physicalWidth=[long]$tab[2]-[long]$tab[0]
        $physicalHeight=[long]$tab[3]-[long]$tab[1]
        $observed.Add([pscustomobject]@{index=$index;automationId=$id;name=$title;selected=$tabs[0].Selected
            bounds=$tab;closeBounds=$close;closeEnabled=$closes[0].IsEnabled
            physicalWidth=$physicalWidth;physicalHeight=$physicalHeight
            logicalWidth=[Math]::Round($physicalWidth*$DpiBase/$ExpectedDpi,3)
            logicalHeight=[Math]::Round($physicalHeight*$DpiBase/$ExpectedDpi,3)
            lastTabGuard=if ($TotalTabs -eq 1) {'SOURCE_BOUND_WORKSPACE_CAN_CLOSE_TAB_GT_ONE'} else {'MULTI_TAB_CLOSE_AVAILABLE'}
            shortcut=if ($index -lt 9) {"Ctrl+$($index+1)"} else {$null}})
    }
    $tabRows=@($Rows | Where-Object {$_.AutomationId -cmatch '^workspace-tab(?:-close)?-'})
    if ($tabRows.Count -ne $expected.Count -or @($tabRows | Where-Object {-not $expected.Contains($_.AutomationId)}).Count) {
        throw 'Matched tabs roster contains hidden, duplicate or foreign tab identities.'
    }
    $ordered=@($observed | Sort-Object index)
    for ($i=1;$i -lt $ordered.Count;$i++) {
        if ($ordered[$i].bounds[0] -le $ordered[$i-1].bounds[2]) {throw 'Matched tabs overlap or are out of order.'}
    }
    return [pscustomobject]@{total=$TotalTabs;selected=$SelectedTab;visible=@($observed)
        sourceCommit=$SourceCommit;identityContract='VISIBLE_LAYOUT_INDEX_FNV1A64_ROW_KEY'
        visibilityContract=$(if ($visibilityDerived) {'DERIVED_CONTIGUOUS_OWNED_VISIBLE_STABLE_IDS'} else {'DECLARED_VISIBLE_STABLE_IDS'})
        closeBoundsContract="SOURCE_DPI_SCALED_24_LOGICAL_TO_${expectedCloseWidth}_PHYSICAL"
        geometryContract='OWNED_UIA_PHYSICAL_BOUNDS_NORMALIZED_BY_DECLARED_DPI'
        closeGuardContract='WORKSPACE_CAN_CLOSE_TAB_GT_ONE_NOT_UIA_ISENABLED'
        evidenceMode='OWNED_UIA_STATE_NOT_GLYPHS_OR_VISUAL_PARITY';hover='VISUAL_ONLY_NOT_EXPOSED_BY_UIA'}
}

function Get-CapMatchedChromeControlObservation {
    param([Parameter(Mandatory)][object[]]$Rows,[Parameter(Mandatory)][int]$ExpectedProcessId,
        [Parameter(Mandatory)][long]$ExpectedDpi,[Parameter(Mandatory)][long]$DpiBase)
    if ($ExpectedDpi -le 0 -or $DpiBase -le 0) {
        throw 'Matched chrome controls require a positive DPI geometry contract.'
    }
    $expectedWidth=[long][Math]::Truncate((24L*$ExpectedDpi+[Math]::Truncate($DpiBase/2))/$DpiBase)
    $expectedHeight=[long][Math]::Truncate((22L*$ExpectedDpi+[Math]::Truncate($DpiBase/2))/$DpiBase)
    $specs=@(
        [pscustomobject]@{identity='workspace-split-right:control';name='Split Right'},
        [pscustomobject]@{identity='workspace-split-down:control';name='Split Down'},
        [pscustomobject]@{identity='workspace-new-tab:control';name='New Tab'}
    )
    $expectedIds=[Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
    foreach ($spec in $specs) {$null=$expectedIds.Add((Get-CapMatchedAutomationId $spec.identity))}
    if ($Rows.Count -ne 3 -or @($Rows | Where-Object {-not $expectedIds.Contains($_.AutomationId)}).Count) {
        throw 'Matched chrome controls require exactly Split Right, Split Down and New Tab.'
    }
    $observed=[Collections.Generic.List[object]]::new()
    foreach ($spec in $specs) {
        $id=Get-CapMatchedAutomationId $spec.identity
        $matches=@($Rows | Where-Object AutomationId -CEQ $id)
        if ($matches.Count -ne 1) {throw 'Matched chrome controls contain a missing or duplicate stable identity.'}
        $row=$matches[0]
        if ($row.Name -cne $spec.name -or $row.ProcessId -isnot [long] -or
            $row.ProcessId -ne $ExpectedProcessId -or $row.ParentAutomationId -cne 'graph' -or
            $row.ControlType -cne 'Button' -or $row.Invokable -isnot [bool] -or -not $row.Invokable -or
            $row.IsEnabled -isnot [bool] -or -not $row.IsEnabled -or
            $row.IsOffscreen -isnot [bool] -or $row.IsOffscreen -or
            $row.Bounds -isnot [array] -or $row.Bounds.Count -ne 4) {
            throw 'Matched chrome control identity, owner, type or visibility differs.'
        }
        $width=[long]$row.Bounds[2]-[long]$row.Bounds[0]
        $height=[long]$row.Bounds[3]-[long]$row.Bounds[1]
        if ($width -ne $expectedWidth -or $height -ne $expectedHeight) {
            throw 'Matched chrome control DPI-scaled 24x22 logical geometry differs.'
        }
        $observed.Add([pscustomobject]@{automationId=$id;name=$spec.name;bounds=@($row.Bounds)
            physicalWidth=$width;physicalHeight=$height
            logicalWidth=[Math]::Round($width*$DpiBase/$ExpectedDpi,3)
            logicalHeight=[Math]::Round($height*$DpiBase/$ExpectedDpi,3)
            controlType='Button';invokable=$true})
    }
    for ($i=1;$i -lt $observed.Count;$i++) {
        if ($observed[$i].bounds[0] -le $observed[$i-1].bounds[2]) {
            throw 'Matched chrome controls overlap or are out of order.'
        }
    }
    return @($observed.ToArray())
}

function Assert-CapRestartEvidence {
    param([Parameter(Mandatory)]$Evidence,[Parameter(Mandatory)][string]$ExpectedDaemonSha256)
    $fail={param($Reason) throw "Restart evidence: $Reason"}
    foreach ($field in @('projectPath','nodeId','connection','counter','rows','beforeAttach','afterAttach','daemon')) {
        if (-not $Evidence.PSObject.Properties[$field]) {& $fail "missing $field"}
    }
    $daemon=$Evidence.daemon;$before=$Evidence.beforeAttach;$after=$Evidence.afterAttach
    foreach ($pair in @(@($daemon,'held'),@($daemon,'jobOwned'),@($before,'retired'),
        @($after,'held'),@($after,'jobOwned'),@($after,'daemonSessionReady'),@($after,'uiaPaneOwned'),@($after,'oldBackendExited'))) {
        if ($pair[0].($pair[1]) -isnot [bool] -or -not $pair[0].($pair[1])) {& $fail 'typed native ownership/retirement flag is unproved'}
    }
    if ($daemon.pid -isnot [long] -or $daemon.pid -le 0 -or $daemon.creationFileTimeUtc -isnot [long] -or
        $daemon.creationFileTimeUtc -le 0 -or $daemon.held -cne $true -or $daemon.jobOwned -cne $true -or
        $daemon.imageSha256 -ne $ExpectedDaemonSha256 -or $Evidence.connection -isnot [long] -or
        $Evidence.connection -le 0 -or $Evidence.counter -isnot [long] -or $Evidence.counter -lt 0 -or
        $Evidence.rows -isnot [array] -or $Evidence.rows.Count -lt 5) {& $fail 'invalid held daemon or transcript authority'}
    $session="graphcode-$($Evidence.nodeId)"
    if ($before.retired -cne $true -or $before.pid -isnot [long] -or $before.pid -le 0 -or
        $before.creationFileTimeUtc -isnot [long] -or $before.creationFileTimeUtc -le 0 -or
        $before.session -cne $session -or $after.session -cne $session -or $after.held -cne $true -or
        $after.jobOwned -cne $true -or $after.daemonSessionReady -cne $true -or $after.uiaPaneOwned -cne $true -or
        $after.pid -isnot [long] -or $after.pid -le 0 -or $after.creationFileTimeUtc -isnot [long] -or
        $after.creationFileTimeUtc -le $before.creationFileTimeUtc -or
        ($after.pid -eq $before.pid -and $after.creationFileTimeUtc -eq $before.creationFileTimeUtc)) {
        & $fail 'old attachment retirement or new owned daemon-session attachment is unproved'
    }
    if ($after.oldBackendPid -isnot [long] -or $after.oldBackendPid -le 0 -or
        $after.backendPid -isnot [long] -or $after.backendPid -le 0 -or
        $after.oldBackendCreationFileTimeUtc -isnot [long] -or $after.oldBackendCreationFileTimeUtc -le 0 -or
        $after.backendCreationFileTimeUtc -isnot [long] -or
        $after.backendCreationFileTimeUtc -le $after.oldBackendCreationFileTimeUtc) {& $fail 'offline backend generation was not replaced'}
    $restart=$null;$restartResponse=$null;$advance=$null;$resume=$null;$resumeResponse=$null;$baseline=$false
    $counterAfter=$null
    $ordinal=0L;$elapsed=0L
    foreach ($row in $Evidence.rows) {
        if ($row.ordinal -isnot [long] -or $row.ordinal -le $ordinal -or $row.elapsedMs -isnot [long] -or
            $row.elapsedMs -lt $elapsed -or $row.connection -ne $Evidence.connection -or
            $row.direction -cnotin @('shell','daemon')) {& $fail 'connection, ordering, duplicate or clock mismatch'}
        $ordinal=$row.ordinal;$elapsed=$row.elapsedMs;$frame=$row.frame
        if ($row.direction -ceq 'daemon' -and $frame.kind -ceq 'error') {& $fail 'daemon error envelope is not confirmation'}
        if ($frame.kind -ceq 'request' -and $row.direction -ceq 'shell') {
            if (-not $frame.command.PSObject.Properties['graphCommand']) {continue}
            $graphCommand=$frame.command.graphCommand
            if ($graphCommand.command.PSObject.Properties['stopNode']) {& $fail 'Stop is not Restart'}
            foreach ($action in @('restartNode','resumeSession')) {
                if (-not $graphCommand.command.PSObject.Properties[$action]) {continue}
                if ($action -ceq 'resumeSession' -and -not $restart) {continue}
                $requestId=[guid]::Empty
                if ($graphCommand.projectPath -cne $Evidence.projectPath -or $graphCommand.command.$action._0 -cne $Evidence.nodeId -or
                    $frame.requestID -isnot [string] -or -not [guid]::TryParseExact($frame.requestID,'D',[ref]$requestId)) {& $fail 'request owner or UUID differs'}
                if ($action -ceq 'restartNode') {
                    if ($null -ne $restart -or -not $baseline) {& $fail 'duplicate restart or missing prior owner counter'}
                    $restart=$row
                } else {
                    if ($null -eq $advance -or $null -ne $resume) {& $fail 'resume precedes counter confirmation or is duplicated'}
                    $resume=$row
                }
            }
        }
        if ($frame.kind -ceq 'response' -and $row.direction -ceq 'daemon') {
            if ($restart -and $frame.requestID -ieq $restart.frame.requestID) {
                if (($frame.PSObject.Properties['success'] -and $frame.success -cne $true) -or
                    (-not $frame.PSObject.Properties['event'] -and -not $frame.PSObject.Properties['success']) -or
                    $restartResponse) {& $fail 'restart response failed or duplicated'}
                $restartResponse=$row
            }
            if ($resume -and $frame.requestID -ieq $resume.frame.requestID) {
                if (($frame.PSObject.Properties['success'] -and $frame.success -cne $true) -or
                    (-not $frame.PSObject.Properties['event'] -and -not $frame.PSObject.Properties['success']) -or
                    $resumeResponse) {& $fail 'resume response failed or duplicated'}
                $resumeResponse=$row
            }
        }
        if ($row.direction -cne 'daemon' -or -not $frame.PSObject.Properties['event']) {continue}
        if ($frame.event.PSObject.Properties['errorOccurred']) {& $fail 'daemon error is not confirmation'}
        $graph=$null;$path=$null
        if ($frame.event.PSObject.Properties['graphChanged']) {
            $graph=$frame.event.graphChanged
            if ($graph.PSObject.Properties['_0']) {$graph=$graph._0}
            $path=$graph.project.path
        } elseif ($frame.event.PSObject.Properties['nodesChanged']) {
            $graph=$frame.event.nodesChanged
            if ($graph.PSObject.Properties['_0']) {$graph=$graph._0}
            $path=$graph.projectPath
        }
        if ($null -eq $graph -or $path -cne $Evidence.projectPath) {continue}
        $nodes=@($graph.nodes | Where-Object id -CEQ $Evidence.nodeId)
        if ($nodes.Count -gt 1) {& $fail 'ambiguous owner'}
        if ($nodes.Count -ne 1) {continue}
        $counter=$nodes[0].sessionRestarts
        if ($counter -isnot [long] -or $counter -lt 0) {& $fail 'malformed owner counter'}
        if (-not $restart -and $counter -eq $Evidence.counter) {$baseline=$true}
        if ($restart -and $counter -gt $Evidence.counter) {
            $state=$nodes[0].state
            $stateProperties=@()
            if ($state -is [pscustomobject]) {$stateProperties=@($state.PSObject.Properties)}
            $stateName=if ($state -is [string]) {$state} elseif ($stateProperties.Count -eq 1) {
                [string]$stateProperties[0].Name
            } else {$null}
            if ($row.elapsedMs-$restart.elapsedMs -gt 30000 -or
                $stateName -cnotin @('idle','running','awaitingInput','blocked','waiting')) {& $fail 'counter confirmation timed out or loop is not unresolved'}
            if (-not $advance) {$advance=$row;$counterAfter=[long]$counter}
        }
    }
    if (-not $restart -or -not $restartResponse -or -not $advance -or -not $resume -or -not $resumeResponse -or
        $after.observedAfterOrdinal -isnot [long] -or $after.observedAfterOrdinal -lt $resumeResponse.ordinal) {
        & $fail 'complete correlated restart, counter advance, checked resume and subsequent attach required'
    }
    return [pscustomobject]@{restartRequestId=$restart.frame.requestID;resumeRequestId=$resume.frame.requestID
        connection=$Evidence.connection;counterBefore=$Evidence.counter;counterAfter=$counterAfter
        status='CONFIRMED_DAEMON_ROUNDTRIP_AND_OWNED_REATTACH';backend='OFFLINE_FIXTURE_NOT_AUTHENTICATED_AGENT'}
}

function Initialize-CapMatchedProxy {
    if ('CapMatchedProxy' -as [type]) {return}
    Add-Type -TypeDefinition @'
using System;
using System.IO;
using System.IO.Pipes;
using System.Text;
using System.Threading;
using System.Threading.Tasks;
public sealed class CapMatchedProxy : IDisposable {
    readonly string listen, upstream, log;
    readonly CancellationTokenSource cancel;
    readonly object gate = new object();
    readonly System.Diagnostics.Stopwatch clock = System.Diagnostics.Stopwatch.StartNew();
    long ordinal;
    public Task Completion { get; private set; }
    public CapMatchedProxy(string listen, string upstream, string log, int milliseconds) {
        this.listen=listen; this.upstream=upstream; this.log=log;
        using (File.Open(log,FileMode.CreateNew,FileAccess.Write,FileShare.Read)) {}
        cancel=new CancellationTokenSource(milliseconds);
        Completion=Task.Run(Run);
    }
    async Task<byte[]> Read(Stream stream,int count,CancellationToken token) {
        byte[] bytes=new byte[count];int offset=0;
        while(offset<count) {
            int n=await stream.ReadAsync(bytes,offset,count-offset,token).ConfigureAwait(false);
            if(n==0) {if(offset==0)return null;throw new InvalidDataException("Truncated proxy frame");}
            offset+=n;
        }
        return bytes;
    }
    async Task Pump(Stream from,Stream to,string direction,int connection,CancellationToken token) {
        while(true) {
            byte[] header=await Read(from,4,token).ConfigureAwait(false);if(header==null)return;
            int count=(header[0]<<24)|(header[1]<<16)|(header[2]<<8)|header[3];
            if(count<1||count>2097152)throw new InvalidDataException("Invalid proxy frame length");
            byte[] body=await Read(from,count,token).ConfigureAwait(false);
            if(body==null)throw new InvalidDataException("Missing proxy frame body");
            lock(gate) {
                string line="{\"ordinal\":"+(++ordinal)+",\"connection\":"+connection+
                    ",\"elapsedMs\":"+clock.ElapsedMilliseconds+",\"direction\":\""+direction+
                    "\",\"frameBase64\":\""+Convert.ToBase64String(body)+"\"}\n";
                File.AppendAllText(log,line,new UTF8Encoding(false));
            }
            await to.WriteAsync(header,0,4,token).ConfigureAwait(false);
            await to.WriteAsync(body,0,body.Length,token).ConfigureAwait(false);
            await to.FlushAsync(token).ConfigureAwait(false);
        }
    }
    async Task Run() {
        int connection=0;
        try {
            while(!cancel.IsCancellationRequested) {
                using(var server=new NamedPipeServerStream(listen,PipeDirection.InOut,1,PipeTransmissionMode.Byte,PipeOptions.Asynchronous|PipeOptions.CurrentUserOnly))
                using(var client=new NamedPipeClientStream(".",upstream,PipeDirection.InOut,PipeOptions.Asynchronous)) {
                    await server.WaitForConnectionAsync(cancel.Token).ConfigureAwait(false);
                    await client.ConnectAsync(5000,cancel.Token).ConfigureAwait(false);
                    connection++;
                    using(var pair=CancellationTokenSource.CreateLinkedTokenSource(cancel.Token)) {
                        var a=Pump(server,client,"shell",connection,pair.Token);
                        var b=Pump(client,server,"daemon",connection,pair.Token);
                        var first=await Task.WhenAny(a,b).ConfigureAwait(false);
                        pair.Cancel();
                        try {await Task.WhenAll(a,b).ConfigureAwait(false);}
                        catch(OperationCanceledException) {if(first.IsFaulted)await first.ConfigureAwait(false);}
                        catch(IOException) {if(first.IsFaulted)await first.ConfigureAwait(false);}
                    }
                }
            }
        } catch(OperationCanceledException) {if(!cancel.IsCancellationRequested)throw;}
    }
    public void Dispose() {
        cancel.Cancel();
        if(!Completion.Wait(5000))throw new TimeoutException("Proxy did not stop");
        cancel.Dispose();
    }
}
'@
}

function Read-CapRestartTranscript {
    param([Parameter(Mandatory)][string]$Path)
    $stream=[IO.File]::Open($Path,[IO.FileMode]::Open,[IO.FileAccess]::Read,[IO.FileShare]::ReadWrite)
    try {
        if ($stream.Length -gt 16MB) {throw 'Restart evidence: bounded transcript exceeded 16 MiB'}
        $reader=[IO.StreamReader]::new($stream,[Text.UTF8Encoding]::new($false,$true))
        try {$text=$reader.ReadToEnd()} finally {$reader.Dispose()}
    } finally {$stream.Dispose()}
    if (-not $text.EndsWith("`n",[StringComparison]::Ordinal)) {
        $failure=[IO.InvalidDataException]::new('Restart evidence: transcript publication pending')
        $failure.Data['CapCaptureCode']='RestartTranscriptPending'
        throw $failure
    }
    return @($text -split "`n" | Where-Object {$_} | ForEach-Object {
        $row=$_ | ConvertFrom-Json -DateKind String
        $frame=[Text.UTF8Encoding]::new($false,$true).GetString([Convert]::FromBase64String($row.frameBase64)) |
            ConvertFrom-Json -DateKind String
        [pscustomobject]@{ordinal=$row.ordinal;connection=$row.connection;elapsedMs=$row.elapsedMs;direction=$row.direction;frame=$frame}
    })
}

function Assert-CapMatchedManifest {
    param([Parameter(Mandatory)]$Manifest,[Parameter(Mandatory)]$Job)
    $plan=Get-CapMatchedCapturePlan -Job $Job
    $manifestClassification=if ($Manifest.PSObject.Properties['evidenceClassification']) {
        $Manifest.evidenceClassification
    } else {$null}
    $manifestOfficial=if ($Manifest.PSObject.Properties['officialParityEvidence']) {
        $Manifest.officialParityEvidence
    } else {$null}
    $expected=@(foreach ($phase in $plan.phases) {
        foreach ($scene in $plan.sceneNames) {"${phase}:$scene"}
        if ($plan.includeRestart) {"${phase}:s-restart-confirmed"}
    })
    $actual=@($Manifest.images | ForEach-Object {"$($_.phase):$($_.scene)"})
    if ($Job.sceneAdapter -cnotin @('S_MATCHED_V12_V1','S_MATCHED_V12_DPI_V1') -or
        $Manifest.sceneAdapter -cne $Job.sceneAdapter -or $Manifest.lane -cne 'S' -or
        $Manifest.status -cne 'COMPLETE' -or $Manifest.executionMode -cne $plan.executionMode -or
        ($null -ne $plan.officialParityEvidence -and
            ($manifestClassification -cne $plan.evidenceClassification -or
                $manifestOfficial -cne $plan.officialParityEvidence)) -or
        $actual.Count -ne $expected.Count -or @($actual | Sort-Object -Unique).Count -ne $expected.Count -or
        (($actual | Sort-Object) -join ',') -cne (($expected | Sort-Object) -join ',') -or
        $Manifest.g11Qualification -cne 'ASSESSABLE_SOURCE_CAPABILITY_NOT_RUNTIME_VALIDATED' -or
        $Manifest.backendTurns -ne 0 -or
        $Manifest.realRestarts.Count -ne $(if ($plan.includeRestart) {$plan.phases.Count} else {0})) {
        throw 'Matched manifest inventory or evidence qualification differs.'
    }
    foreach ($phase in $(if ($plan.includeRestart) {$plan.phases} else {@()})) {
        $restarts=@($Manifest.realRestarts | Where-Object phase -CEQ $phase)
        if ($restarts.Count -ne 1) {throw 'Matched manifest must retain one real restart per phase.'}
        $null=Assert-CapRestartEvidence -Evidence $restarts[0].evidence -ExpectedDaemonSha256 $Job.binaries.daemon.sha256
    }
    foreach ($image in $Manifest.images) {
        if ($image.captureMode -cne 'PRINTWINDOW' -or $image.observedState.readSucceeded -cne $true -or
            $image.observedState.evidenceMode -cne 'OWNED_UIA_READ_NOT_VISUAL_PARITY') {
            throw 'Matched manifest requires actual images with owned state observations.'
        }
    }
}

function Assert-CapSceneContract {
    param([Parameter(Mandatory)]$Job)
    if ($Job.lane -ceq 'S' -and $Job.sceneAdapter -ceq 'S_MATCHED_V12_DPI_V1') {
        Assert-CapDataRecord $Job @{authority=[pscustomobject];captureContract=[pscustomobject];scenes=[array]
            fixture=[pscustomobject];binaries=[pscustomobject]} 'DPI-parametric matched scene'
        Assert-CapDataRecord $Job.authority @{centralCaptureLeaseGrantedByThisArtifact=[bool]
            sWorkerMayLaunchGui=[bool]} 'DPI-parametric matched scene authority'
        $contract=$Job.captureContract
        Assert-CapDataRecord $contract @{geometrySchemaVersion=[long];phases=[array];sceneCountPerPhase=[long]
            placement=[string];logicalClientWH=[array];expectedWindowDpi=[long];dpiBase=[long]
            expectedPhysicalClientWH=[array];minimumPhysicalWorkAreaWH=[array]
            windowIdentities=[pscustomobject];geometryDerivation=[string]
            canvasZoomPercentLogical=[long];rawCaptureResamplingAllowed=[bool]
            cleanupReserveSeconds=[long];estimatedSeconds=[long]} 'DPI-parametric matched geometry'
        Assert-CapDataRecord $Job.binaries.backendFixture @{sha256=[string];sourceSha256=[string]
            networkAllowed=[bool]} 'DPI-parametric matched backend fixture'
        if ($Job.authority.centralCaptureLeaseGrantedByThisArtifact -cne $false -or
            $Job.authority.sWorkerMayLaunchGui -cne $false -or $contract.geometrySchemaVersion -ne 3 -or
            ($contract.phases -join ',') -cne 'before,after' -or $contract.sceneCountPerPhase -ne 18 -or
            $contract.placement -cne 'MEASURED_FIT_WORKAREA' -or
            ($contract.logicalClientWH -join ',') -cne '1440,900' -or
            $contract.expectedWindowDpi -ne 192 -or $contract.dpiBase -ne 96 -or
            ($contract.expectedPhysicalClientWH -join ',') -cne '2880,1800' -or
            ($contract.minimumPhysicalWorkAreaWH -join ',') -cne '2906,1910' -or
            $contract.geometryDerivation -cne 'AdjustWindowRectExForDpi' -or
            $contract.canvasZoomPercentLogical -ne 100 -or $contract.rawCaptureResamplingAllowed -cne $false -or
            $contract.cleanupReserveSeconds -ne 90 -or $contract.estimatedSeconds -lt 1 -or
            $contract.estimatedSeconds -gt 1710 -or
            ($Job.scenes.name -join ',') -cne ((Get-CapMatchedSceneNames) -join ',')) {
            throw 'DPI-parametric matched scene inventory, geometry or non-authority differs.'
        }
        foreach ($phase in @('before','after')) {
            $identity=$contract.windowIdentities.$phase
            Assert-CapDataRecord $identity @{
                sourceContract=[string];sourceCommit=[string];expectedWindowDpi=[long]
                requestedOuterWH=[array];expectedInitialClientWH=[array];expectedInitialOuterWH=[array]
                expectedPhysicalClientWH=[array];expectedAdjustedOuterWH=[array]
                windowStyleForAdjustment=[long];windowExStyleForAdjustment=[long]
                expectedRuntimeWindowStyle=[long]
                expectedRuntimeWindowExStyle=[long];hasMenu=[bool];geometryDerivation=[string]
            } "DPI-parametric $phase source window identity"
            Assert-CapDataRecord $Job.binaries.$phase @{
                source=[string];binaryBuiltAtSource=[string]
            } "DPI-parametric $phase binary source identity"
            if ($identity.sourceContract -cne 'GRAPHCODE_MAIN_WINDOW_V1' -or
                $identity.sourceCommit -cne $Job.binaries.$phase.source -or
                $identity.sourceCommit -cne $Job.binaries.$phase.binaryBuiltAtSource -or
                $identity.sourceCommit -cnotmatch '^[a-f0-9]{40}$' -or
                $identity.expectedWindowDpi -ne 192 -or
                ($identity.requestedOuterWH -join ',') -cne '1280,820' -or
                ($identity.expectedInitialClientWH -join ',') -cne '1254,710' -or
                ($identity.expectedInitialOuterWH -join ',') -cne '1280,820' -or
                ($identity.expectedPhysicalClientWH -join ',') -cne '2880,1800' -or
                ($identity.expectedAdjustedOuterWH -join ',') -cne '2906,1910' -or
                $identity.windowStyleForAdjustment -ne 47120384 -or
                $identity.windowExStyleForAdjustment -ne 0 -or
                $identity.expectedRuntimeWindowStyle -ne 382664704 -or
                $identity.expectedRuntimeWindowExStyle -ne 256 -or
                $identity.hasMenu -cne $true -or
                $identity.geometryDerivation -cne 'SOURCE_CREATEWINDOWEX_PLUS_WIN32_NORMALIZATION') {
                throw "DPI-parametric $phase source window identity differs."
            }
        }
        if ($Job.PSObject.Properties['focusedCapture']) {
            if ($contract.windowIdentities.before.sourceCommit -cne $Job.head -or
                $contract.windowIdentities.after.sourceCommit -cne $Job.head) {
                throw 'Focused DPI-parametric current-source window identity differs.'
            }
        } elseif ($contract.windowIdentities.before.sourceCommit -cne 'a8b09434fe41a61030fd290f7d065ec6d0db8005' -or
            $contract.windowIdentities.before.sourceCommit -ceq $contract.windowIdentities.after.sourceCommit) {
            throw 'DPI-parametric historical baseline window identity differs.'
        }
        foreach ($scene in $Job.scenes) {
            Assert-CapDataRecord $scene @{name=[string];naturalWidthBeforeAfter=[array]} 'DPI matched scene width'
            if ($scene.naturalWidthBeforeAfter.Count -ne 2 -or
                @($scene.naturalWidthBeforeAfter | Where-Object {$_ -isnot [long] -or $_ -ne 250}).Count) {
                throw 'DPI-parametric matched scene requires exact 250 logical-pixel source widths.'
            }
        }
        foreach ($binary in @('daemon','backendFixture')) {
            if ($Job.binaries.$binary.sha256 -cnotmatch '^[A-Fa-f0-9]{64}$') {
                throw 'DPI-parametric matched scene requires hash-bound daemon and backend fixture.'
            }
        }
        if ($Job.binaries.backendFixture.networkAllowed -cne $false) {
            throw 'DPI-parametric matched backend fixture must prohibit network.'
        }
        $seed=@('run','graphcode-11111111-1111-4111-8111-000000000001','-d',
            'cmd.exe','/Q','/K','echo Offline card fixture - no backend')
        if (($Job.binaries.offlineZmx.seedArgumentOrder -join [char]0) -cne ($seed -join [char]0)) {
            throw 'DPI-parametric matched scene requires the exact cmd-only seed vector.'
        }
        $sourceHash=[Convert]::ToHexString([Security.Cryptography.SHA256]::HashData(
            [Text.UTF8Encoding]::new($false).GetBytes((Get-CapMatchedBackendSource))))
        if ($Job.binaries.backendFixture.sourceSha256 -ne $sourceHash) {
            throw 'DPI-parametric matched scene requires its canonical harmless backend source hash.'
        }
        $null=Get-CapMatchedCapturePlan -Job $Job
        return
    }
    if ($Job.lane -ceq 'S' -and $Job.sceneAdapter -ceq 'S_MATCHED_V12_V1') {
        Assert-CapDataRecord $Job @{authority=[pscustomobject];captureContract=[pscustomobject];scenes=[array]
            fixture=[pscustomobject];binaries=[pscustomobject]} 'Matched scene'
        Assert-CapDataRecord $Job.authority @{centralCaptureLeaseGrantedByThisArtifact=[bool];sWorkerMayLaunchGui=[bool]} 'Matched scene authority'
        $contract=$Job.captureContract
        Assert-CapDataRecord $contract @{phases=[array];sceneCountPerPhase=[long];windowOuterXYWH=[array]
            expectedClientWH=[array];dpi=[long];canvasZoomPercent=[long];cleanupReserveSeconds=[long];estimatedSeconds=[long]} 'Matched scene geometry'
        Assert-CapDataRecord $Job.binaries.backendFixture @{sha256=[string];sourceSha256=[string];networkAllowed=[bool]} 'Matched scene backend fixture'
        if ($Job.authority.centralCaptureLeaseGrantedByThisArtifact -cne $false -or
            $Job.authority.sWorkerMayLaunchGui -cne $false -or
            ($contract.phases -join ',') -cne 'before,after' -or $contract.sceneCountPerPhase -ne 18 -or
            ($contract.windowOuterXYWH -join ',') -cne '30,30,1456,959' -or
            ($contract.expectedClientWH -join ',') -cne '1440,900' -or $contract.dpi -ne 96 -or
            $contract.canvasZoomPercent -ne 100 -or $contract.cleanupReserveSeconds -ne 90 -or
            $contract.estimatedSeconds -lt 1 -or $contract.estimatedSeconds -gt 1710 -or
            ($Job.scenes.name -join ',') -cne ((Get-CapMatchedSceneNames) -join ',')) {throw 'Matched scene inventory, geometry or non-authority differs.'}
        foreach ($scene in $Job.scenes) {
            Assert-CapDataRecord $scene @{name=[string];naturalWidthBeforeAfter=[array]} 'Matched scene width'
            if ($scene.naturalWidthBeforeAfter.Count -ne 2 -or
                @($scene.naturalWidthBeforeAfter | Where-Object {$_ -isnot [long] -or $_ -ne 250}).Count) {throw 'Matched scene requires exact 250px source widths.'}
        }
        foreach ($binary in @('daemon','backendFixture')) {
            if ($Job.binaries.$binary.sha256 -cnotmatch '^[A-Fa-f0-9]{64}$') {throw 'Matched scene requires hash-bound real daemon and offline backend fixture.'}
        }
        if ($Job.binaries.backendFixture.networkAllowed -cne $false) {throw 'Matched scene backend fixture must prohibit network.'}
        $seed=@('run','graphcode-11111111-1111-4111-8111-000000000001','-d','cmd.exe','/Q','/K','echo Offline card fixture - no backend')
        if (($Job.binaries.offlineZmx.seedArgumentOrder -join [char]0) -cne ($seed -join [char]0)) {throw 'Matched scene requires the exact cmd-only seed vector.'}
        $sourceHash=[Convert]::ToHexString([Security.Cryptography.SHA256]::HashData(
            [Text.UTF8Encoding]::new($false).GetBytes((Get-CapMatchedBackendSource))))
        if ($Job.binaries.backendFixture.sourceSha256 -ne $sourceHash) {throw 'Matched scene requires its canonical harmless backend source hash.'}
        $null=Get-CapMatchedCapturePlan -Job $Job
        return
    }
    if ($Job.lane -ceq 'D' -and $Job.sceneAdapter -ceq 'D_QUICK_CHAT_V1') {
        Write-CapTrace -Command $MyInvocation.MyCommand.Name -Parameters $PSBoundParameters
        Assert-CapDataRecord $Job @{authority=[pscustomobject];captureContract=[pscustomobject];scenes=[array];fixture=[pscustomobject]} 'D scene job'
        Assert-CapDataRecord $Job.authority @{centralCaptureLeaseGrantedByThisArtifact=[bool];dWorkerMayLaunchGui=[bool]} 'D non-authority'
        $contract=$Job.captureContract
        Assert-CapDataRecord $contract @{phases=[array];sceneCountPerPhase=[long];expectedClientWH=[array];dpi=[long]
            canvasZoomPercent=[long];placement=[string];estimatedSeconds=[long];cleanupReserveSeconds=[long]
            requireLiveMissingChat=[bool];requireLiveSavedAgentSplit=[bool]} 'D scene contract'
        if ($Job.authority.centralCaptureLeaseGrantedByThisArtifact -or $Job.authority.dWorkerMayLaunchGui -or
            ($contract.phases -join ',') -cne 'before,after' -or $contract.sceneCountPerPhase -ne 10 -or
            ($contract.expectedClientWH -join ',') -cne '1440,952' -or $contract.dpi -ne 96 -or
            $contract.canvasZoomPercent -ne 100 -or $contract.placement -cne 'MEASURED_FIT_WORKAREA' -or
            $contract.estimatedSeconds -le 0 -or $contract.estimatedSeconds -gt 1710 -or $contract.cleanupReserveSeconds -ne 90 -or
            $Job.scenes.Count -ne 10 -or (($Job.scenes | ForEach-Object name) -join ',') -cne ((Get-CapDSceneNames) -join ',')) {
            throw 'D scene, geometry, budget or non-authority contract differs from the closed adapter.'
        }
        if ($contract.requireLiveMissingChat -or $contract.requireLiveSavedAgentSplit) {
            throw 'D live missing-chat and saved Agent/Split obligations are NotExecuted; required-live requests refuse.'
        }
        if ($contract.PSObject.Properties['requireRuntimeDpiAwareness'] -and $contract.requireRuntimeDpiAwareness) {
            throw 'Runtime DPI awareness is unverified; a required-runtime-awareness job refuses.'
        }
        foreach ($scene in $Job.scenes) {
            Assert-CapDataRecord $scene @{name=[string];naturalWidthBeforeAfter=[array]} 'D scene'
            if ($scene.naturalWidthBeforeAfter.Count -ne 2 -or
                @($scene.naturalWidthBeforeAfter | Where-Object {$_ -isnot [long] -or $_ -lt 1 -or $_ -gt 1000}).Count -ne 0) {
                throw 'D canvas widths must bind both frozen source phases.'
            }
        }
        Assert-CapDataRecord $Job.fixture @{sha256=[string];mappingSha256=[string];originalRoot=[string];offlinePeerReference=[pscustomobject]} 'D fixture'
        Assert-CapDataRecord $Job.fixture.offlinePeerReference @{sha256=[string]} 'D peer'
        Assert-CapDataRecord $Job.binaries.offlineZmx @{sha256=[string];seedCommand=[array]} 'D seed'
        if (($Job.binaries.offlineZmx.seedCommand -join [char]0) -cne (@('/Q','/K','echo D_OFFLINE_QUICKCHAT_FIXTURE') -join [char]0)) {
            throw 'D requires the exact cmd-only seed command.'
        }
        foreach ($digest in @($Job.fixture.sha256,$Job.fixture.mappingSha256,$Job.fixture.offlinePeerReference.sha256,$Job.binaries.offlineZmx.sha256)) {
            if ($digest -notmatch '^[A-Fa-f0-9]{64}$') { throw 'D scene input digest is missing or invalid.' }
        }
        return
    }
    if ($Job.lane -cne 'B' -or $Job.sceneAdapter -cne 'B_FIVE_SCENES_V1') {
        throw 'Unsupported scene adapter; generic identity does not implement C/D/E scene execution.'
    }
    Assert-CapDataRecord $Job @{ authority = [pscustomobject]; captureContract = [pscustomobject]
        scenes = [array]; fixture = [pscustomobject] } 'B scene job'
    Assert-CapDataRecord $Job.authority @{ centralCaptureLeaseGrantedByThisArtifact = [bool]
        bWorkerMayLaunchGui = [bool] } 'Job non-authority'
    Assert-CapDataRecord $Job.captureContract @{ phases = [array]; sceneCountPerPhase = [long]
        windowOuterXYWH = [array]; expectedClientWH = [array]; dpi = [long]; canvasZoomPercent = [long] } 'B geometry'
    Assert-CapDataRecord $Job.fixture @{ sha256 = [string]; mappingSha256 = [string]
        originalRoot = [string]; offlinePeerReference = [pscustomobject] } 'B fixture'
    Assert-CapDataRecord $Job.fixture.offlinePeerReference @{ sha256 = [string] } 'Offline peer'
    Assert-CapDataRecord $Job.binaries.offlineZmx @{ sha256 = [string]; seedArgumentOrder = [array] } 'Offline seed'
    if ($Job.authority.centralCaptureLeaseGrantedByThisArtifact -or $Job.authority.bWorkerMayLaunchGui -or
        ($Job.captureContract.phases -join ',') -cne 'before,after' -or
        $Job.captureContract.sceneCountPerPhase -ne 5 -or
        ($Job.captureContract.windowOuterXYWH -join ',') -cne '30,30,1456,959' -or
        ($Job.captureContract.expectedClientWH -join ',') -cne '1440,900' -or
        $Job.captureContract.dpi -ne 96 -or $Job.captureContract.canvasZoomPercent -ne 100 -or
        $Job.scenes.Count -ne 5 -or
        (($Job.scenes | ForEach-Object name) -join ',') -cne 'project-alpha,project-beta,overview,workspace,actions') {
        throw 'B scene, geometry, zoom or non-authority contract differs from the implemented adapter.'
    }
    $seed = @('run', 'graphcode-11111111-1111-4111-8111-000000000001', '-d',
        'cmd.exe', '/Q', '/K', 'echo Offline card fixture - no backend')
    if (($Job.binaries.offlineZmx.seedArgumentOrder -join [char]0) -cne ($seed -join [char]0)) {
        throw 'B scene adapter requires the exact offline cmd-only seed vector.'
    }
    foreach ($digest in @($Job.fixture.sha256, $Job.fixture.mappingSha256,
        $Job.fixture.offlinePeerReference.sha256, $Job.binaries.offlineZmx.sha256)) {
        if ($digest -notmatch '^[A-Fa-f0-9]{64}$') { throw 'Scene input SHA256 digest is missing or invalid.' }
    }
}

function Get-CapDSceneNames {
    return @('d-quick-chats-canvas','d-chat-primary-shell','d-chat-history-roles','d-chat-show-graph-destination',
        'd-neighbor-sidebar','d-neighbor-overview','d-neighbor-project','d-normal-panel-expanded',
        'd-normal-panel-collapsed','d-normal-route-away-project')
}

function Assert-CapDFixture {
    param([Parameter(Mandatory)]$Fixture,[Parameter(Mandatory)][string]$ProjectRoot)
    Assert-CapDataRecord $Fixture @{schemaVersion=[long];sceneAdapter=[string];fixtureUtc=[string];graphs=[array];chats=[array];layouts=[array]} 'D fixture data'
    $utc=ConvertTo-CapUtcInstant -Value $Fixture.fixtureUtc -Field 'fixtureUtc'
    $seconds=($utc-[DateTime]::new(2001,1,1,0,0,0,[DateTimeKind]::Utc)).TotalSeconds
    if ($Fixture.schemaVersion -ne 1 -or $Fixture.sceneAdapter -cne 'D_QUICK_CHAT_V1' -or
        $Fixture.createdAt -isnot [ValueType] -or [Math]::Abs([double]$Fixture.createdAt-$seconds) -gt 0.001 -or
        $seconds -le 10800 -or $Fixture.graphs.Count -ne 1 -or $Fixture.chats.Count -ne 2 -or $Fixture.layouts.Count -ne 3) {
        throw 'D fixture schema, frozen Swift-reference date or inventory differs.'
    }
    $graph=$Fixture.graphs[0]
    $project=Join-Path $ProjectRoot 'D Offline Capture Fixture'
    if ($graph.id -cne 'd-capture-graph' -or $graph.project.name -cne 'D Offline Capture Fixture' -or
        $graph.project.path -cne $project -or $graph.nodes.Count -ne 2 -or $graph.edges.Count -ne 0) { throw 'D graph identity differs.' }
    $ids=@('33333333-3333-4333-8333-333333333333','44444444-4444-4444-8444-444444444444',
        'AAAAAAAA-AAAA-4AAA-8AAA-AAAAAAAAAAAA','BBBBBBBB-BBBB-4BBB-8BBB-BBBBBBBBBBBB')
    foreach ($i in 0..1) {
        $chat=$Fixture.chats[$i]
        if ($chat.id -cne $ids[$i] -or $chat.title -cne @('Quick Chat capture fixture','Quick Chat history fixture')[$i] -or
            $chat.backend -cne @('claudeCode','copilot')[$i] -or $chat.createdAt -isnot [ValueType] -or
            [Math]::Abs([double]$chat.createdAt-($seconds-@(2100,10800)[$i])) -gt 0.001 -or $null -ne $chat.activity) {
            throw 'D chat identity, backend or frozen date differs.'
        }
        $node=$graph.nodes[$i]
        if ($node.id -cne $ids[$i+2] -or $node.title -cne @('Loop workspace fixture','Secondary loop fixture')[$i] -or
            $node.loopType -cne 'turnBased' -or $node.state -cne @('running','idle')[$i] -or
            $node.createdAt -isnot [ValueType] -or [double]$node.createdAt -le 0) { throw 'D normal-loop identity or date differs.' }
    }
    $metric=$graph.nodes[0].metricHistory
    if ($metric -isnot [array] -or $metric.Count -ne 2 -or $metric[0].value -isnot [ValueType] -or
        $metric[1].value -isnot [ValueType] -or $metric[0].value -ne 3 -or $metric[1].value -ne 2 -or
        $graph.nodes[0].inputTokens -ne 256 -or $graph.nodes[0].outputTokens -ne 128) {
        throw 'D normal-loop metric requires two numeric object samples and declared synthetic tokens.'
    }
    foreach ($i in 0..2) {
        $layout=$Fixture.layouts[$i]
        $expectedProject=if ($i -lt 2) {'graphcode://quick-chats'} else {$project}
        if ($layout.schemaVersion -ne 2 -or $layout.project -cne $expectedProject -or $layout.loop -cne $ids[$i] -or
            $layout.selectedTab -ne 0 -or $layout.tabs.Count -ne 1 -or $layout.tabs[0].id -ne ($i+1) -or
            $layout.tabs[0].direction -cne 'horizontal' -or $layout.tabs[0].focused -ne 0 -or
            $layout.tabs[0].panes.Count -ne 1 -or $layout.tabs[0].panes[0].id -cne $ids[$i] -or
            $layout.tabs[0].panes[0].agent -isnot [bool] -or $layout.tabs[0].panes[0].agent -ne ($i -eq 2)) {
            throw 'D layout binding, topology or role differs from the two-seed restored-Shell contract.'
        }
    }
}

function Get-CapDLayoutPath {
    param([Parameter(Mandatory)][string]$LayoutBase,[Parameter(Mandatory)][string]$ProjectKey,[Parameter(Mandatory)][string]$LoopId)
    $suffixFor={param([string]$Text)
        $bytes=[Security.Cryptography.SHA256]::HashData([Text.Encoding]::UTF8.GetBytes($Text))
        [Convert]::ToHexString([byte[]]$bytes[7..0]).ToLowerInvariant()
    }
    $base=if ($LayoutBase.EndsWith('.json',[StringComparison]::Ordinal)) {$LayoutBase.Substring(0,$LayoutBase.Length-5)} else {$LayoutBase}
    $projectPath="$base.$(& $suffixFor $ProjectKey).json"
    $file=if ($LoopId -cmatch '^[A-Za-z0-9_-]{1,128}$') {"$LoopId.json"} else {"loop-$(& $suffixFor $LoopId).json"}
    return [pscustomobject]@{ProjectPath=$projectPath;LoopPath=(Join-Path (Split-Path -Parent $projectPath) $file)}
}

function Test-CapDSessionCommand {
    param([Parameter(Mandatory)][string]$CommandLine,[Parameter(Mandatory)][string[]]$SessionNames)
    $expected=@('graphcode-33333333-3333-4333-8333-333333333333','graphcode-44444444-4444-4444-8444-444444444444')
    if (($SessionNames -join ',') -cne ($expected -join ',')) { throw 'D session recovery requires the two exact declared chat sessions.' }
    foreach ($name in $SessionNames) {
        if ($CommandLine -cmatch ('(?:^|\s|")'+[regex]::Escape($name)+'(?=$|\s|")')) { return $true }
    }
    return $false
}

function Get-CapDGeometry {
    param([Parameter(Mandatory)]$Metrics,[Parameter(Mandatory)][int[]]$WorkArea)
    if ($Metrics.Dpi -ne 96 -or $WorkArea.Count -ne 4 -or $Metrics.ClientBounds.Count -ne 4 -or
        $Metrics.OuterBounds.Count -ne 4) { throw 'D geometry requires measured 96 DPI and ordered rectangles.' }
    $outer=$Metrics.OuterBounds;$client=$Metrics.ClientBounds
    $width=1440+($outer[2]-$outer[0])-($client[2]-$client[0])
    $height=952+($outer[3]-$outer[1])-($client[3]-$client[1])
    if ($width -lt 1440 -or $height -lt 952 -or $WorkArea[2]-$WorkArea[0] -lt $width -or $WorkArea[3]-$WorkArea[1] -lt $height) {
        throw 'D requested client and measured frame do not fit the work area.'
    }
    return [pscustomobject]@{x=$WorkArea[0];y=$WorkArea[1];width=$width;height=$height
        outerBounds=@($WorkArea[0],$WorkArea[1],($WorkArea[0]+$width),($WorkArea[1]+$height))}
}

function Get-CapDObservation {
    param([Parameter(Mandatory)][object[]]$Candidates,[Parameter(Mandatory)][int]$ExpectedProcessId,
        [Parameter(Mandatory)][ValidateSet('chats','primary','history','project','overview','expanded','collapsed','missing','roles-component')][string]$State,
        [Parameter(Mandatory)][ValidateSet('before','after')][string]$Phase)
    $rows=@($Candidates | ForEach-Object {if ($_.PSObject.Properties['Current']) {$_.Current} else {$_}})
    foreach ($row in $rows) {$null=Assert-CapUiaProcessIds -ExpectedProcessId $ExpectedProcessId -ObservedProcessIds @([int]$row.ProcessId)}
    $root=@($rows | Where-Object AutomationId -CEQ 'graphcode-root')
    $graph=@($rows | Where-Object AutomationId -CEQ 'graph')
    if ($root.Count -ne 1 -or $graph.Count -ne 1 -or $root[0].IsOffscreen -or $graph[0].IsOffscreen -or
        $root[0].BoundingRectangle.Width -le 0 -or $graph[0].BoundingRectangle.Width -le 0) { throw 'D observation requires one healthy owned root and Graph.' }
    $required=[Collections.Generic.List[object]]::new()
    $require={param([string]$Prefix,[string]$Name)
        $found=@($rows | Where-Object {([string]$_.AutomationId).StartsWith($Prefix,[StringComparison]::Ordinal) -and $_.Name -ceq $Name})
        if ($found.Count -ne 1 -or $found[0].IsOffscreen -or $found[0].BoundingRectangle.Width -le 0 -or
            $found[0].BoundingRectangle.Height -le 0) { throw "D observation requires one bounded $Prefix/$Name; found=$($found.Count)." }
        $required.Add([pscustomobject]@{name=$found[0].Name;automationId=$found[0].AutomationId;bounds=$found[0].BoundingRectangle})
    }
    switch ($State) {
        'chats' {& $require 'quick-chat-card-' 'Quick Chat capture fixture'; & $require 'quick-chat-card-' 'Quick Chat history fixture'}
        {$_ -in @('primary','history')} {
            if ($Phase -ceq 'after') {
                & $require 'workspace-quick-chat-bar-' $(if ($State -ceq 'primary') {'Quick Chat capture fixture'} else {'Quick Chat history fixture'})
                & $require 'workspace-tab-' 'Shell tab'
                & $require 'workspace-restart-session-' 'Restart session'
                & $require 'workspace-show-graph-' 'Show in Graph'
                if (@($rows | Where-Object {$_.AutomationId -match '^workspace-(toggle-panel|detail-|stop-)'}).Count -ne 0) { throw 'D chat workspace exposes normal-loop details or actions.' }
            } else {
                $tabs=@($rows | Where-Object {$_.AutomationId -match '^workspace-tab-[0-9]+$'})
                if ($tabs.Count -ne 1) { throw 'Baseline D chat requires its actual single restored tab.' }
                & $require 'workspace-tab-' $tabs[0].Name
            }
        }
        {$_ -in @('project','overview')} {
            & $require 'canvas-card-' 'Loop workspace fixture'; & $require 'canvas-card-' 'Secondary loop fixture'
            if (@($rows | Where-Object {$_.AutomationId -match '^workspace-(tab-|quick-chat-bar-|loop-bar-|detail-|toggle-panel-)'}).Count -ne 0) { throw 'D route-away still exposes workspace chrome.' }
        }
        'expanded' {
            & $require 'workspace-loop-bar-' 'Selected loop workspace'; & $require 'workspace-toggle-panel-' 'Collapse loop panel'
            & $require 'workspace-detail-sparkline-' 'Metric sparkline'; & $require 'workspace-detail-start-' 'Start time'
            & $require 'workspace-detail-usage-' '384 tokens'; & $require 'workspace-tab-' 'Agent tab'
        }
        'collapsed' {
            & $require 'workspace-loop-bar-' 'Selected loop workspace'; & $require 'workspace-toggle-panel-' 'Expand loop panel'
            & $require 'workspace-tab-' 'Agent tab'
            if (@($rows | Where-Object AutomationId -Like 'workspace-detail-*').Count -ne 0) { throw 'Collapsed D panel still exposes details.' }
        }
        'missing' {
            & $require 'workspace-tab-' 'Shell tab'
            if (@($rows | Where-Object {$_.AutomationId -match '^workspace-(quick-chat-bar-|restart-session-|show-graph-)'}).Count -ne 0) { throw 'Missing-bound-chat component still exposes chat controls.' }
        }
        'roles-component' {& $require 'workspace-tab-' 'Shell tab'; & $require 'workspace-tab-' 'Agent tab'; & $require 'workspace-tab-' 'Split tab'}
    }
    return [pscustomobject]@{state=$State;phase=$Phase;readSucceeded=$true;healthyRoot=$true;observations=@($required)
        evidenceMode='DATA_PREDICATE_NOT_LIVE_OBSERVATION';backendAgentAttach=$false;restartInvoked=$false}
}

function Get-CapDPeerFrames {
    param([Parameter(Mandatory)]$Frame,[Parameter(Mandatory)]$Fixture,[Parameter(Mandatory)][ref]$Sequence)
    $project=$Fixture.graphs[0].project
    if ($Frame.kind -ceq 'hello') {
        if ($Frame.version -ne 2) { throw 'D peer requires protocol 2.' }
        return [ordered]@{version=2;kind='hello';supportedVersions=@(1,2);selectedVersion=2}
    }
    Assert-CapDataRecord $Frame @{version=[long];kind=[string];requestID=[string];command=[pscustomobject]} 'D peer request'
    if ($Frame.version -ne 2 -or $Frame.kind -cne 'request' -or @($Frame.command.PSObject.Properties).Count -ne 1) { throw 'D peer refuses malformed command.' }
    $verb=@($Frame.command.PSObject.Properties)[0].Name
    $payload=$Frame.command.$verb
    if ($payload -isnot [pscustomobject]) { throw 'D peer refuses malformed payload.' }
    $keys=@($payload.PSObject.Properties | ForEach-Object Name)
    $response=[ordered]@{version=2;kind='response';requestID=$Frame.requestID;success=$true}
    switch -CaseSensitive ($verb) {
        'listRecentProjects' {
            if ($keys.Count -ne 0) { throw 'D peer refuses extra payload.' }
            $response.Remove('success');$response.event=@{recentProjectsListed=@(@{path=$project.path;name=$project.name;remote=$false;lastOpenedAt=0})}
            $Sequence.Value++
            return @($response,@{version=2;kind='event';sequence=$Sequence.Value;event=@{graphChanged=$Fixture.graphs[0]}})
        }
        'listQuickChats' {
            if ($keys.Count -ne 0) { throw 'D peer refuses extra payload.' }
            $response.Remove('success');$response.event=@{quickChatsListed=@($Fixture.chats)}
        }
        'openQuickChat' {
            if (($keys -join ',') -cne 'id' -or $payload.id -cnotin @($Fixture.chats | ForEach-Object id)) { throw 'D peer refuses unknown chat.' }
            $chat=@($Fixture.chats | Where-Object id -CEQ $payload.id);$Sequence.Value++
            return @($response,@{version=2;kind='event';sequence=$Sequence.Value;event=@{quickChatChanged=$chat[0]}})
        }
        {$_ -cin @('openProject','readProjectGraph')} {
            if (($keys -join ',') -cne 'path' -or $payload.path -cne $project.path) { throw 'D peer refuses foreign project.' }
            $response.Remove('success');$response.event=@{graphChanged=$Fixture.graphs[0]}
        }
        'graphCommand' {
            if ((($keys | Sort-Object) -join ',') -cne 'command,projectPath' -or $payload.projectPath -cne $project.path -or
                $payload.command -isnot [pscustomobject] -or @($payload.command.PSObject.Properties).Count -ne 1 -or
                @($payload.command.PSObject.Properties)[0].Name -cne 'resumeSession' -or
                $payload.command.resumeSession -isnot [pscustomobject] -or
                (@($payload.command.resumeSession.PSObject.Properties | ForEach-Object Name) -join ',') -cne '_0' -or
                $payload.command.resumeSession._0 -cne 'AAAAAAAA-AAAA-4AAA-8AAA-AAAAAAAAAAAA') { throw 'D peer refuses all but exact metadata-only resumeSession.' }
        }
        {$_ -cin @('restoreOpenProjects','openGlobalGraph')} {if ($keys.Count -ne 0) { throw 'D peer refuses extra payload.' }}
        default { throw "D peer refuses unapproved command '$verb'." }
    }
    return $response
}

function Get-CapBPeerSource {
    return @'
param([Parameter(Mandatory)][string] $PipeName, [Parameter(Mandatory)][string] $FixturePath)
$ErrorActionPreference = "Stop"
$fixture = Get-Content -LiteralPath $FixturePath -Raw | ConvertFrom-Json -AsHashtable
function Read-Bytes($stream, [int] $length) {
    $bytes = [byte[]]::new($length)
    $offset = 0
    while ($offset -lt $length) {
        $count = $stream.Read($bytes, $offset, $length - $offset)
        if ($count -eq 0) {
            if ($offset -ne 0) { throw [IO.InvalidDataException]::new("Truncated fixture peer frame.") }
            return $null
        }
        $offset += $count
    }
    return ,$bytes
}
function Send-Frame($stream, $frame) {
    $data = [Text.Encoding]::UTF8.GetBytes(($frame | ConvertTo-Json -Depth 32 -Compress))
    $length = [uint32]$data.Length
    $header = [byte[]]@((($length -shr 24) -band 255), (($length -shr 16) -band 255), (($length -shr 8) -band 255), ($length -band 255))
    $stream.Write($header, 0, 4)
    $stream.Write($data, 0, $data.Length)
    $stream.Flush()
}
$null = @{ version = 2; kind = "hello"; supportedVersions = @(1,2); selectedVersion = 2 } |
    ConvertTo-Json -Depth 32 -Compress | ConvertFrom-Json -AsHashtable
[Console]::Out.WriteLine("CAP_PEER_READY:$([DateTime]::UtcNow.ToString('o')):$([Diagnostics.Stopwatch]::GetTimestamp())")
$sequence = 0
while ($true) {
    $server = [IO.Pipes.NamedPipeServerStream]::new($PipeName, [IO.Pipes.PipeDirection]::InOut, 1)
    try {
        $server.WaitForConnection()
        $published = $false
        while ($server.IsConnected) {
            $header = Read-Bytes $server 4
            if ($null -eq $header) { break }
            $length = ([int]$header[0] -shl 24) -bor ([int]$header[1] -shl 16) -bor ([int]$header[2] -shl 8) -bor $header[3]
            if ($length -le 0 -or $length -gt 2097152) { throw [IO.InvalidDataException]::new("Invalid frame length $length") }
            $bytes = Read-Bytes $server $length
            if ($null -eq $bytes) { throw [IO.InvalidDataException]::new("Missing fixture peer frame body.") }
            try {
                $frame = [Text.UTF8Encoding]::new($false,$true).GetString($bytes) | ConvertFrom-Json -AsHashtable
            } catch [ArgumentException] { throw [IO.InvalidDataException]::new("Invalid fixture peer JSON.",$_.Exception) }
            if ($frame -isnot [Collections.IDictionary]) { throw [IO.InvalidDataException]::new("Invalid fixture peer envelope.") }
            if ($frame.kind -eq "hello") {
                Send-Frame $server @{ version = 2; kind = "hello"; supportedVersions = @(1,2); selectedVersion = 2 }
                continue
            }
            if ($frame.kind -ne "request") { throw [IO.InvalidDataException]::new("Unexpected frame kind") }
            if ($frame.command -isnot [Collections.IDictionary] -or $frame.command.Count -eq 0) {
                throw [IO.InvalidDataException]::new("Invalid fixture peer command.")
            }
            $command = @($frame.command.Keys)[0]
            $response = @{ version = 2; kind = "response"; requestID = $frame.requestID; success = $true }
            if ($command -eq "listRecentProjects") {
                $response.Remove("success")
                $response.event = @{ recentProjectsListed = @($fixture.graphs | ForEach-Object { $_.project }) }
            } elseif ($command -eq "listQuickChats") {
                $response.Remove("success")
                $response.event = @{ quickChatsListed = @() }
            }
            Send-Frame $server $response
            if (-not $published -and $command -eq "listRecentProjects") {
                foreach ($graph in $fixture.graphs) {
                    $sequence++
                    Send-Frame $server @{ version = 2; kind = "event"; sequence = $sequence; event = @{ graphChanged = $graph } }
                }
                $published = $true
            }
        }
    } catch [IO.InvalidDataException] {
        [Console]::Error.WriteLine("CAP_PEER_PROTOCOL_REFUSAL: $($_.Exception.Message)")
    } catch [IO.IOException], [ObjectDisposedException] {
    } catch {
        [Console]::Error.WriteLine("CAP_PEER_FATAL: $($_.Exception)")
        throw
    } finally { $server.Dispose() }
}
'@
}

function Get-CapDPeerSource {
    return @'
param([string]$PipeName,[string]$FixturePath,[string]$CommandLog,[string]$ModulePath,[string]$ModuleSha256)
$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest
if ((Get-FileHash -LiteralPath $ModulePath -Algorithm SHA256).Hash -ne $ModuleSha256) {
    throw 'D fixture peer module hash changed.'
}
Import-Module $ModulePath -Force -WarningAction SilentlyContinue
$fixture = Get-Content -LiteralPath $FixturePath -Raw | ConvertFrom-Json -DateKind String
function Read-Exact([IO.Stream]$Stream,[int]$Length) {
    $bytes = [byte[]]::new($Length)
    $offset = 0
    while ($offset -lt $Length) {
        $read = $Stream.Read($bytes,$offset,$Length-$offset)
        if ($read -eq 0) {
            if ($offset -ne 0) { throw [IO.InvalidDataException]::new('Truncated fixture peer frame.') }
            return $null
        }
        $offset += $read
    }
    return ,$bytes
}
$null = @{version=2;kind='hello';supportedVersions=@(1,2);selectedVersion=2} |
    ConvertTo-Json -Depth 40 -Compress | ConvertFrom-Json -DateKind String
[Console]::Out.WriteLine("CAP_PEER_READY:$([DateTime]::UtcNow.ToString('o')):$([Diagnostics.Stopwatch]::GetTimestamp())")
$sequence = 0
while ($true) {
    $pipe = [IO.Pipes.NamedPipeServerStream]::new($PipeName,[IO.Pipes.PipeDirection]::InOut,1)
    $clientIo = $true
    try {
        $pipe.WaitForConnection()
        while ($pipe.IsConnected) {
            $header = Read-Exact $pipe 4
            if ($null -eq $header) { break }
            $length = ([int]$header[0] -shl 24) -bor ([int]$header[1] -shl 16) -bor ([int]$header[2] -shl 8) -bor $header[3]
            if ($length -le 0 -or $length -gt 2097152) { throw [IO.InvalidDataException]::new('Invalid fixture peer frame length.') }
            $bytes = Read-Exact $pipe $length
            if ($null -eq $bytes) { throw [IO.InvalidDataException]::new('Missing fixture peer frame body.') }
            try {
                $frame = [Text.UTF8Encoding]::new($false,$true).GetString($bytes) | ConvertFrom-Json -DateKind String
            } catch [ArgumentException] { throw [IO.InvalidDataException]::new('Invalid fixture peer JSON.',$_.Exception) }
            if ($frame -isnot [pscustomobject] -or -not $frame.PSObject.Properties['kind'] -or
                -not $frame.PSObject.Properties['version']) { throw [IO.InvalidDataException]::new('Invalid fixture peer envelope.') }
            $clientIo = $false
            try {
                $responses = @(Get-CapDPeerFrames -Frame $frame -Fixture $fixture -Sequence ([ref]$sequence))
            } catch {
                if ($_.Exception.Message -match '^D peer (requires|refuses|request\b)') {
                    throw [IO.InvalidDataException]::new($_.Exception.Message,$_.Exception)
                }
                throw
            }
            [IO.File]::AppendAllText($CommandLog,($frame | ConvertTo-Json -Depth 20 -Compress)+"`n",[Text.UTF8Encoding]::new($false))
            $clientIo = $true
            foreach ($response in $responses) {
                $payload = [Text.Encoding]::UTF8.GetBytes(($response | ConvertTo-Json -Depth 40 -Compress))
                $size = $payload.Length
                $prefix = [byte[]]@((($size -shr 24)-band 255),(($size -shr 16)-band 255),(($size -shr 8)-band 255),($size-band 255))
                $pipe.Write($prefix,0,4)
                $pipe.Write($payload,0,$payload.Length)
                $pipe.Flush()
            }
        }
    } catch [IO.InvalidDataException] {
        [Console]::Error.WriteLine("CAP_PEER_PROTOCOL_REFUSAL: $($_.Exception.Message)")
    } catch [IO.IOException], [ObjectDisposedException] {
        if (-not $clientIo) {
            [Console]::Error.WriteLine("CAP_PEER_FATAL: $($_.Exception)")
            throw
        }
    } catch {
        [Console]::Error.WriteLine("CAP_PEER_FATAL: $($_.Exception)")
        throw
    } finally { $pipe.Dispose() }
}
'@
}

function Read-CapBoundJson {
    param([Parameter(Mandatory)][string]$Root, [Parameter(Mandatory)]$Reference)
    Assert-CapDataRecord $Reference @{ path = [string]; sha256 = [string] } 'Artifact reference'
    $path = Assert-CapArtifactPath -Root $Root -Path $Reference.path
    $bytes = [IO.File]::ReadAllBytes($path)
    if ($Reference.sha256 -notmatch '^[A-Fa-f0-9]{64}$' -or
        [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData($bytes)) -ne $Reference.sha256) {
        throw "Bound artifact hash mismatch: $path"
    }
    $offset = if ($bytes.Length -ge 3 -and $bytes[0] -eq 0xEF -and $bytes[1] -eq 0xBB -and $bytes[2] -eq 0xBF) { 3 } else { 0 }
    $json = [Text.UTF8Encoding]::new($false, $true).GetString($bytes, $offset, $bytes.Length - $offset)
    $document = [Text.Json.JsonDocument]::Parse($json)
    try {
        $visit = {
            param([Text.Json.JsonElement]$Element)
            if ($Element.ValueKind -eq [Text.Json.JsonValueKind]::Object) {
                $names = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
                foreach ($property in $Element.EnumerateObject()) {
                    if (-not $names.Add($property.Name)) { throw "Duplicate JSON field in bound artifact: $($property.Name)" }
                    & $visit $property.Value
                }
            } elseif ($Element.ValueKind -eq [Text.Json.JsonValueKind]::Array) {
                foreach ($item in $Element.EnumerateArray()) { & $visit $item }
            }
        }
        & $visit $document.RootElement
    } finally { $document.Dispose() }
    return ConvertFrom-Json -InputObject $json -DateKind String
}

function Invoke-CapAdmissionGit {
    param([Parameter(Mandatory)][string]$Repository, [Parameter(Mandatory)][string[]]$Arguments)
    $output = @(& git --no-pager --no-optional-locks -c core.quotepath=false -c core.fsmonitor=false -C $Repository @Arguments 2>&1)
    if ($LASTEXITCODE -ne 0) { throw "Source identity Git command failed ($($Arguments -join ' ')): $($output -join [Environment]::NewLine)" }
    return $output
}

function Assert-CapSourceArchive {
    param([Parameter(Mandatory)][string]$Root, [Parameter(Mandatory)][string]$Repository,
        [Parameter(Mandatory)][string]$Commit, [Parameter(Mandatory)]$Receipt)
    $sourceRoot = Assert-CapArtifactPath -Root $Root -Path $Receipt.sourceRoot
    # This is archive byte validation, not a claim that compilation was observed by this process.
    $treeSpec = if ($Receipt.sourceSubdirectory -ceq '.') { "$Commit`^{tree}" }
        elseif ($Receipt.sourceSubdirectory -ceq 'graphcode-windows') { "${Commit}:graphcode-windows" }
        else { throw 'Fresh source coverage must be the full repository or graphcode-windows, not a narrowed input subset.' }
    $tree = [string](Invoke-CapAdmissionGit $Repository @('rev-parse', '--verify', $treeSpec))
    if ($tree -cne $Receipt.sourceTree) { throw 'Fresh source tree does not match the named Git object.' }
    $entries = @(Invoke-CapAdmissionGit $Repository @('ls-tree', '-r', $tree))
    $expected = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
    $gitlinks = [Collections.Generic.List[string]]::new()
    foreach ($entry in $entries) {
        if ($entry -notmatch '^(100644|100755|160000) (blob|commit) ([a-f0-9]{40})\t([^\r\n\t"]+)$') {
            throw "Unsupported source archive entry: $entry"
        }
        $mode, $kind, $blob, $relative = $Matches[1], $Matches[2], $Matches[3], $Matches[4]
        if ($mode -eq '160000' -and $kind -eq 'commit') { $gitlinks.Add("$relative=$blob"); continue }
        if ($kind -cne 'blob' -or -not $expected.Add($relative)) { throw 'Invalid or duplicate source archive path.' }
        $file = Assert-CapArtifactPath -Root $Root -Path (Join-Path $sourceRoot $relative.Replace('/', '\'))
        $stream = [IO.File]::OpenRead($file)
        $hash = [Security.Cryptography.IncrementalHash]::CreateHash([Security.Cryptography.HashAlgorithmName]::SHA1)
        try {
            $hash.AppendData([Text.Encoding]::UTF8.GetBytes("blob $($stream.Length)`0"))
            $buffer = [byte[]]::new(65536)
            while (($read = $stream.Read($buffer, 0, $buffer.Length)) -gt 0) { $hash.AppendData($buffer, 0, $read) }
            $actual = [Convert]::ToHexString($hash.GetHashAndReset()).ToLowerInvariant()
        } finally { $hash.Dispose(); $stream.Dispose() }
        if ($actual -cne $blob) { throw "Fresh source bytes differ from the named Git object: $relative" }
    }
    $files = @(Get-ChildItem -LiteralPath $sourceRoot -Recurse -Force -File)
    if ($expected.Count -le 0 -or $files.Count -ne $expected.Count) { throw 'Fresh source archive has missing or additional files.' }
    foreach ($file in $files) {
        $relative = [IO.Path]::GetRelativePath($sourceRoot, $file.FullName).Replace('\', '/')
        if (-not $expected.Contains($relative)) { throw "Untracked fresh source input: $relative" }
    }
    return [pscustomobject]@{ tree = $tree; files = $expected.Count; gitlinks = @($gitlinks) }
}

function Assert-CapFocusedJobIdentity {
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$Root,[Parameter(Mandatory)]$Job,
        [Parameter(Mandatory)]$Authorization,[Parameter(Mandatory)][string]$JobSha256)
    Write-CapTrace -Command $MyInvocation.MyCommand.Name -Parameters $PSBoundParameters
    Assert-CapDataRecord $Job @{lane=[string];head=[string];base=[string];captureTree=[string]
        sourceRepository=[string];binaries=[pscustomobject]} 'Focused job identity'
    Assert-CapDataRecord $Authorization @{authorizationId=[string];lane=[string];head=[string]
        sourceTree=[string];jobManifestSha256=[string];beforeBinarySha256=[string]
        afterBinarySha256=[string]} 'Focused authorization identity'
    $plan=Get-CapMatchedCapturePlan -Job $Job
    if ($plan.executionMode -cne 'FOCUSED_LIVE_CAPTURE' -or
        $Authorization.lane -cne $Job.lane -or $Authorization.head -cne $Job.head -or
        $Authorization.sourceTree -cne $Job.captureTree -or
        $Authorization.jobManifestSha256 -ne $JobSha256 -or $Job.base -cne $Job.head) {
        throw 'Focused authorization does not bind the exact current source job.'
    }
    $repository=[IO.Path]::GetFullPath($Job.sourceRepository)
    if (-not [IO.Path]::IsPathFullyQualified($Job.sourceRepository) -or
        $Job.sourceRepository -notmatch '^[A-Za-z]:\\' -or $Job.sourceRepository.Substring(2).Contains(':') -or
        $Job.sourceRepository -match '(^|\\)\.\.?($|\\)') {
        throw 'Focused source repository must be an explicit safe local path.'
    }
    $ancestor=$repository
    while ($ancestor) {
        if ((Get-Item -LiteralPath $ancestor -Force).Attributes -band [IO.FileAttributes]::ReparsePoint) {
            throw 'Focused source repository has a reparse-point ancestor.'
        }
        $ancestor=Split-Path -Parent $ancestor
    }
    if ([string](Invoke-CapAdmissionGit $repository @('rev-parse','HEAD')) -cne $Job.head -or
        [string](Invoke-CapAdmissionGit $repository @('rev-parse','HEAD^{tree}')) -cne $Job.captureTree -or
        @(Invoke-CapAdmissionGit $repository @('status','--porcelain','--untracked-files=all')).Count -ne 0) {
        throw 'Focused source repository is not clean at the exact source head and tree.'
    }
    foreach ($phase in @('before','after')) {
        $binary=$Job.binaries.$phase
        Assert-CapDataRecord $binary @{path=[string];sha256=[string];source=[string]
            binaryBuiltAtSource=[string]} "Focused $phase binary"
        $path=Assert-CapArtifactPath -Root $Root -Path $binary.path
        if ($binary.source -cne $Job.head -or $binary.binaryBuiltAtSource -cne $Job.head -or
            $binary.sha256 -cnotmatch '^[A-Fa-f0-9]{64}$' -or
            (Get-FileHash -LiteralPath $path -Algorithm SHA256).Hash -ne $binary.sha256 -or
            $Authorization."${phase}BinarySha256" -ne $binary.sha256) {
            throw "Focused $phase binary does not bind the exact current source head."
        }
    }
    return [pscustomobject]@{
        head=$Job.head;tree=$Job.captureTree;lane=$Job.lane;sourceRepository=$repository
        phases=@($plan.phases);scenes=@($plan.sceneNames)
        attestation='FOCUSED_CURRENT_CLEAN_SOURCE_AND_HASH_BOUND_BINARIES'
    }
}

function Assert-CapJobIdentity {
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$Root, [Parameter(Mandatory)]$Job,
        [Parameter(Mandatory)]$Lease, [Parameter(Mandatory)][string]$JobSha256,
        [switch]$OfflineTestData)
    Write-CapTrace -Command $MyInvocation.MyCommand.Name -Parameters $PSBoundParameters
    Assert-CapDataRecord $Job @{ lane = [string]; head = [string]; base = [string]
        sourceRepository = [string]; admission = [pscustomobject]; binaries = [pscustomobject] } 'Job identity'
    Assert-CapDataRecord $Job.admission @{ schemaVersion = [long]; reviewedHead = [string]
        reviewAcceptance = [pscustomobject]; equivalence = [pscustomobject]; ci = [pscustomobject] } 'Job admission'
    Assert-CapDataRecord $Lease @{ lane = [string]; head = [string]; base = [string]; jobManifestSha256 = [string]
        reviewedHead = [string]; reviewAcceptanceSha256 = [string]; equivalenceSha256 = [string]
        ciInventorySha256 = [string]; ciRuns = [array]
        beforeBuildReceiptSha256 = [string]; afterBuildReceiptSha256 = [string]
        beforeBinarySha256 = [string]; afterBinarySha256 = [string] } 'Lease identity'
    if ($Job.admission.schemaVersion -ne 1 -or $Job.lane -cnotmatch '^[A-Z]$' -or
        $Lease.lane -cne $Job.lane -or $Lease.head -cne $Job.head -or $Lease.base -cne $Job.base -or
        $Lease.jobManifestSha256 -ne $JobSha256 -or $Lease.reviewedHead -cne $Job.admission.reviewedHead -or
        $Lease.reviewAcceptanceSha256 -ne $Job.admission.reviewAcceptance.sha256 -or
        $Lease.equivalenceSha256 -ne $Job.admission.equivalence.sha256 -or
        $Lease.ciInventorySha256 -ne $Job.admission.ci.sha256) {
        throw 'Lease-bound job identity differs from the separately supplied coordinator lease.'
    }
    $repository = [IO.Path]::GetFullPath($Job.sourceRepository)
    if (-not [IO.Path]::IsPathFullyQualified($Job.sourceRepository) -or
        $Job.sourceRepository -notmatch '^[A-Za-z]:\\' -or $Job.sourceRepository.Substring(2).Contains(':') -or
        $Job.sourceRepository -match '(^|\\)\.\.?($|\\)') { throw 'Source repository must be an explicit safe local path.' }
    $ancestor = $repository
    while ($ancestor) {
        if ((Get-Item -LiteralPath $ancestor -Force).Attributes -band [IO.FileAttributes]::ReparsePoint) {
            throw 'Source repository has a reparse-point ancestor.'
        }
        $ancestor = Split-Path -Parent $ancestor
    }
    if ([string](Invoke-CapAdmissionGit $repository @('rev-parse', '--show-object-format')) -cne 'sha1') {
        throw 'Unsupported Git source object format.'
    }
    foreach ($commit in @($Job.head, $Job.base, $Job.admission.reviewedHead)) {
        if ($commit -cnotmatch '^[a-f0-9]{40}$' -or
            [string](Invoke-CapAdmissionGit $repository @('rev-parse', '--verify', "$commit`^{commit}")) -cne $commit) {
            throw 'Named source head/base/reviewed head is not an existing exact Git commit.'
        }
        $null = Invoke-CapAdmissionGit $repository @('merge-base', '--is-ancestor', $Job.base, $Job.head)
    }
    if ([string](Invoke-CapAdmissionGit $repository @('rev-parse', 'HEAD')) -cne $Job.head -or
        @(Invoke-CapAdmissionGit $repository @('status', '--porcelain', '--untracked-files=all')).Count -ne 0) {
        throw 'Named source repository is not clean at the exact job head.'
    }
    $review = Read-CapBoundJson $Root $Job.admission.reviewAcceptance
    $equivalence = Read-CapBoundJson $Root $Job.admission.equivalence
    Assert-CapDataRecord $review @{ schemaVersion = [long]; verdict = [string]; evidenceMode = [string]
        reviewedHead = [string]; reviewedBase = [string] } 'Review acceptance'
    Assert-CapDataRecord $equivalence @{ schemaVersion = [long]; reviewedHead = [string]; head = [string]
        reviewedBase = [string]; base = [string]; headDeltaPaths = [array]; baseDeltaPaths = [array] } 'Equivalence proof'
    $reviewMode = if ($OfflineTestData) { 'OFFLINE_TEST_DATA_NOT_REVIEW' } else { 'COORDINATOR_ADMITTED_REVIEW' }
    if ($review.schemaVersion -ne 1 -or $equivalence.schemaVersion -ne 1 -or
        $review.verdict -cne 'ACCEPT' -or $review.evidenceMode -cne $reviewMode -or
        $review.reviewedHead -cne $Job.admission.reviewedHead -or
        $equivalence.reviewedHead -cne $review.reviewedHead -or $equivalence.reviewedBase -cne $review.reviewedBase -or
        $equivalence.head -cne $Job.head -or $equivalence.base -cne $Job.base -or
        $review.reviewedBase -cnotmatch '^[a-f0-9]{40}$') { throw 'Reviewed reference/equivalence identity is not coordinator-bound acceptance.' }
    $null = Invoke-CapAdmissionGit $repository @('rev-parse', '--verify', "$($review.reviewedBase)`^{commit}")
    foreach ($pair in @(
        @($review.reviewedHead, $Job.head, 'headDeltaPaths'),
        @($review.reviewedBase, $Job.base, 'baseDeltaPaths')
    )) {
        $delta = @(Invoke-CapAdmissionGit $repository @('diff', '--name-only', '--no-renames', '--no-ext-diff',
            '--no-textconv', $pair[0], $pair[1], '--'))
        $declared = @($equivalence.($pair[2]))
        if (($delta -join "`0") -cne ($declared -join "`0") -or @($declared | Where-Object { $_ -isnot [string] }).Count) {
            throw 'Equivalence proof does not name the complete exact Git delta.'
        }
        foreach ($path in $delta) {
            # Docs and capture/test harnesses are not product build inputs; every other path is protected.
            $productRoot = $path -match '^(graphcode-windows|graphcode|graphcoded|graphcode-cli|GraphcodeKit|ThirdParty|Tuist)/'
            $nonProduct = -not $productRoot -and ($path -cmatch '\.md$' -or
                $path -cmatch '^(windows-tests/|Tools/[^/]+/Tests/)' -or
                $path -cmatch '^Tools/windows/(UiCaptureDriver\.psm1|Invoke-UiCapture(?:Worker)?\.ps1|fixtures/matched-v12\.json)$')
            if (-not $nonProduct) { throw "Non-equivalent product/provider/build input diff: $path" }
        }
    }
    $ci = Read-CapBoundJson $Root $Job.admission.ci
    Assert-CapDataRecord $ci @{ schemaVersion = [long]; repository = [string]; head = [string]
        evidenceMode = [string]; observedUtc = [string]; runs = [array] } 'CI inventory'
    Assert-CapDataRecord $Job.admission.ci @{ runs = [array] } 'Job CI identity'
    $ciMode = if ($OfflineTestData) { 'OFFLINE_TEST_DATA_NOT_LIVE_CI' } else { 'COORDINATOR_ADMITTED_GITHUB_API_SNAPSHOT' }
    if ($ci.schemaVersion -ne 1 -or $ci.repository -cne 'scgopi/GraphCode' -or $ci.head -cne $Job.head -or
        $ci.evidenceMode -cne $ciMode -or $ci.runs.Count -le 0 -or
        $ci.runs.Count -ne $Job.admission.ci.runs.Count -or $ci.runs.Count -ne $Lease.ciRuns.Count -or
        (ConvertTo-CapUtcInstant $ci.observedUtc 'CI observedUtc') -gt [DateTime]::UtcNow) {
        throw 'CI inventory identity, mode, observation time or run count differs from the lease-bound job.'
    }
    $runIds = [Collections.Generic.HashSet[long]]::new()
    $contextIds = [Collections.Generic.HashSet[long]]::new()
    $contextCount = 0
    for ($i = 0; $i -lt $ci.runs.Count; $i++) {
        $run = $ci.runs[$i]
        Assert-CapDataRecord $run @{ id = [long]; run_attempt = [long]; head_sha = [string]
            status = [string]; conclusion = [string]; total_count = [long]; jobs = [array] } 'CI run'
        foreach ($identity in @($Job.admission.ci.runs[$i], $Lease.ciRuns[$i])) {
            Assert-CapDataRecord $identity @{ id = [long]; attempt = [long] } 'Bound CI run identity'
            if ($identity.id -ne $run.id -or $identity.attempt -ne $run.run_attempt) { throw 'CI run identity/attempt differs from the lease.' }
        }
        if ($run.id -le 0 -or $run.run_attempt -le 0 -or -not $runIds.Add($run.id) -or
            $run.head_sha -cne $Job.head -or $run.status -cne 'completed' -or $run.conclusion -cne 'success') {
            throw 'CI run is not exact-head completed success with a unique positive identity.'
        }
        if ($run.total_count -le 0 -or $run.total_count -ne $run.jobs.Count) {
            throw 'CI inventory must contain a positive complete context count.'
        }
        foreach ($context in $run.jobs) {
            Assert-CapDataRecord $context @{ id = [long]; run_id = [long]; head_sha = [string]; name = [string]
                status = [string]; conclusion = [string]; configuredSkip = [bool] } 'CI context'
            if ($context.id -le 0 -or -not $contextIds.Add($context.id) -or $context.run_id -ne $run.id -or
                $context.head_sha -cne $Job.head -or $context.status -cne 'completed' -or
                ($context.conclusion -cne 'success' -and
                    -not ($context.conclusion -ceq 'skipped' -and $context.configuredSkip))) {
                throw 'CI context is not exact-head green or an explicitly configured skip.'
            }
            $contextCount++
        }
    }
    $builds = [ordered]@{}
    foreach ($phase in @('before', 'after')) {
        $binary = $Job.binaries.$phase
        Assert-CapDataRecord $binary @{ path = [string]; sha256 = [string]; source = [string]
            binaryBuiltAtSource = [string]; buildReceipt = [pscustomobject] } "$phase binary"
        if ($Lease."${phase}BuildReceiptSha256" -ne $binary.buildReceipt.sha256 -or
            $Lease."${phase}BinarySha256" -ne $binary.sha256) { throw 'Lease-bound build receipt/binary identity differs.' }
        $commit = if ($phase -ceq 'before') { $Job.base } else { $Job.head }
        $receipt = Read-CapBoundJson $Root $binary.buildReceipt
        Assert-CapDataRecord $receipt @{ schemaVersion = [long]; evidenceMode = [string]; sourceCommit = [string]
            sourceTree = [string]; sourceRoot = [string]; sourceSubdirectory = [string]
            binaryBuiltAtSource = [string]; archive = [pscustomobject]; log = [pscustomobject]
            rawReceipt = [pscustomobject]; executablePath = [string]; executableSha256 = [string]
            startedUtc = [string]; finishedUtc = [string]; exitCode = [long]; command = [string]; inputs = [array] } "$phase fresh build receipt"
        $buildMode = if ($OfflineTestData) { 'OFFLINE_TEST_DATA_NOT_PRODUCT_BUILD' } else { 'SEPARATE_FRESH_BUILD' }
        if ($receipt.schemaVersion -ne 1 -or $receipt.evidenceMode -cne $buildMode -or
            $binary.source -cne $commit -or $binary.binaryBuiltAtSource -cne $commit -or
            $receipt.sourceCommit -cne $commit -or $receipt.binaryBuiltAtSource -cne $commit -or
            $receipt.exitCode -ne 0 -or $receipt.executablePath -cne $binary.path -or
            $receipt.executableSha256 -ne $binary.sha256 -or $receipt.inputs.Count -le 0) {
            throw 'Fresh build provenance must name the exact phase source and actual built-at commit.'
        }
        $started = ConvertTo-CapUtcInstant $receipt.startedUtc 'Build startedUtc'
        $finished = ConvertTo-CapUtcInstant $receipt.finishedUtc 'Build finishedUtc'
        if ($finished -lt $started -or $finished -gt [DateTime]::UtcNow) { throw 'Fresh build timestamps are reversed or future-dated.' }
        $binaryPath = Assert-CapArtifactPath -Root $Root -Path $binary.path
        if ($binary.sha256 -notmatch '^[A-Fa-f0-9]{64}$' -or
            (Get-FileHash -LiteralPath $binaryPath -Algorithm SHA256).Hash -ne $binary.sha256) {
            throw "$phase binary hash mismatch against the separately produced fresh build."
        }
        $artifactPaths = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
        foreach ($reference in @($receipt.archive, $receipt.log) + @($receipt.inputs)) {
            Assert-CapDataRecord $reference @{ path = [string]; sha256 = [string] } 'Build artifact'
            $path = Assert-CapArtifactPath -Root $Root -Path $reference.path
            if (-not $artifactPaths.Add($path)) { throw 'Duplicate fresh build artifact/input path.' }
            if ($reference.sha256 -notmatch '^[A-Fa-f0-9]{64}$' -or
                (Get-FileHash -LiteralPath $path -Algorithm SHA256).Hash -ne $reference.sha256) {
                throw "Fresh build artifact hash mismatch: $path"
            }
        }
        $raw = Read-CapBoundJson $Root $receipt.rawReceipt
        Assert-CapDataRecord $raw @{ sourceSha = [string]; builtAtSha = [string]; sourceTree = [string]
            sourceExportSha256 = [string]; executableSha256 = [string]; exitCode = [long]
            startedUtc = [string]; finishedUtc = [string]; command = [string] } 'Original build receipt'
        if ($raw.sourceSha -cne $commit -or $raw.builtAtSha -cne $commit -or $raw.sourceTree -cne $receipt.sourceTree -or
            $raw.sourceExportSha256 -ne $receipt.archive.sha256 -or $raw.executableSha256 -ne $binary.sha256 -or
            $raw.exitCode -ne 0 -or $raw.startedUtc -cne $receipt.startedUtc -or
            $raw.finishedUtc -cne $receipt.finishedUtc -or $raw.command -cne $receipt.command) {
            throw 'Original build receipt does not agree with its relocated fresh-build artifacts.'
        }
        $source = Assert-CapSourceArchive -Root $Root -Repository $repository -Commit $commit -Receipt $receipt
        $builds[$phase] = [ordered]@{ source = $binary.source; binaryBuiltAtSource = $binary.binaryBuiltAtSource
            sha256 = $binary.sha256; receiptSha256 = $binary.buildReceipt.sha256
            sourceTree = $source.tree; sourceFiles = $source.files; gitlinks = $source.gitlinks }
    }
    return [pscustomobject]@{
        head = $Job.head; base = $Job.base; lane = $Job.lane; reviewedHead = $Job.admission.reviewedHead
        sourceRepository = $repository; ciInventorySha256 = $Job.admission.ci.sha256
        ciRuns = $ci.runs.Count; ciContexts = $contextCount
        equivalenceSha256 = $Job.admission.equivalence.sha256; builds = [pscustomobject]$builds
        attestation = 'LEASE_BOUND_ARTIFACT_VALIDATION_NOT_OBSERVED_COMPILATION_OR_LIVE_CI'
    }
}

function ConvertTo-CapUtcInstant {
    param(
        [Parameter(Mandatory)][string]$Value,
        [Parameter(Mandatory)][string]$Field
    )
    Write-CapTrace -Command $MyInvocation.MyCommand.Name -Parameters $PSBoundParameters


    if ($Value -notmatch '(?i)(?:Z|[+-]\d{2}:\d{2})$') {
        throw "$Field must include an explicit UTC marker or numeric offset."
    }
    try {
        return [DateTimeOffset]::Parse(
            $Value,
            [Globalization.CultureInfo]::InvariantCulture,
            [Globalization.DateTimeStyles]::None
        ).UtcDateTime
    } catch {
        throw "$Field is not a valid offset-qualified timestamp: $Value"
    }
}

function ConvertTo-CapUtcDateTime {
    param(
        [Parameter(Mandatory)][AllowNull()]$Value,
        [Parameter(Mandatory)][string]$Field
    )
    Write-CapTrace -Command $MyInvocation.MyCommand.Name -Parameters $PSBoundParameters

    if ($null -eq $Value) { throw "$Field is required." }
    if ($Value -is [DateTime]) {
        if ($Value.Kind -ne [DateTimeKind]::Utc) {
            throw "$Field must be an explicitly UTC DateTime."
        }
        return $Value
    }
    if ($Value -is [DateTimeOffset]) { return $Value.UtcDateTime }
    throw "$Field must be a UTC DateTime or DateTimeOffset."
}

function Get-CapLeaseWindow {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$GrantedUtc,
        [Parameter(Mandatory)][string]$ExpiresUtc,
        [Parameter(Mandatory)][double]$MaximumMinutes,
        [Parameter(Mandatory)][DateTime]$NowUtc
    )
    Write-CapTrace -Command $MyInvocation.MyCommand.Name -Parameters $PSBoundParameters


    if ($NowUtc.Kind -ne [DateTimeKind]::Utc) {
        throw 'Lease validation clock must be an explicitly UTC DateTime.'
    }
    $granted = ConvertTo-CapUtcInstant -Value $GrantedUtc -Field 'grantedUtc'
    $expires = ConvertTo-CapUtcInstant -Value $ExpiresUtc -Field 'expiresUtc'
    $durationMinutes = ($expires - $granted).TotalMinutes
    if ($MaximumMinutes -le 0 -or $MaximumMinutes -gt 30 -or
        $durationMinutes -le 0 -or $durationMinutes -gt $MaximumMinutes -or
        $durationMinutes -gt 30 -or $granted -gt $NowUtc -or $expires -le $NowUtc) {
        throw 'Coordinator lease is expired, future-dated, or exceeds the 30-minute allocation ceiling.'
    }
    return [pscustomobject]@{
        GrantedUtc = $granted
        ExpiresUtc = $expires
        WorkerDeadlineUtc = $expires.AddSeconds(-90)
        DurationMinutes = $durationMinutes
        MaximumMinutes = $MaximumMinutes
        NowUtc = $NowUtc
    }
}

function Get-CapAuthorizedWorkerDeadline {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$WorkerDeadlineUtc,
        [Parameter(Mandatory)]$LeaseWindow,
        [Parameter(Mandatory)][DateTime]$NowUtc
    )
    Write-CapTrace -Command $MyInvocation.MyCommand.Name -Parameters $PSBoundParameters


    if ($NowUtc.Kind -ne [DateTimeKind]::Utc) {
        throw 'Worker deadline validation clock must be an explicitly UTC DateTime.'
    }
    $deadline = ConvertTo-CapUtcInstant -Value $WorkerDeadlineUtc -Field 'workerDeadlineUtc'
    if ($deadline -ne $LeaseWindow.WorkerDeadlineUtc) {
        throw 'Coordinator authorization worker deadline does not match the validated lease cleanup reserve.'
    }
    if ($deadline -le $NowUtc) {
        throw 'Coordinator-granted worker deadline has already expired.'
    }
    return $deadline
}

function New-CapJournalFailure {
    param([string]$Class, [string]$Message, [AllowNull()][Exception]$Inner = $null)
    $failure = [IO.IOException]::new("$Class`: $Message", $Inner)
    $failure.Data['CapJournalFailure'] = $Class
    return $failure
}

function Get-CapJournalNativeError {
    param([Exception]$Exception)
    for ($current = $Exception; $null -ne $current; $current = $current.InnerException) {
        if ($current -is [IO.IOException] -or $current -is [UnauthorizedAccessException]) {
            return '{0:X8}' -f ([long]$current.HResult -band 4294967295L)
        }
    }
    return '{0:X8}' -f ([long]$Exception.HResult -band 4294967295L)
}

function ConvertFrom-CapJournalBytes {
    param([byte[]]$Bytes)
    if ($Bytes.Length -ge 3 -and $Bytes[0] -eq 239 -and $Bytes[1] -eq 187 -and $Bytes[2] -eq 191) {
        throw (New-CapJournalFailure 'JournalEncoding' 'Published JSON must be UTF-8 without BOM.')
    }
    try { $json = [Text.UTF8Encoding]::new($false, $true).GetString($Bytes) }
    catch { throw (New-CapJournalFailure 'JournalEncoding' $_.Exception.Message $_.Exception) }
    try {
        $document = [Text.Json.JsonDocument]::Parse($json)
        try {
            $visit = {
                param([Text.Json.JsonElement]$Element)
                if ($Element.ValueKind -eq [Text.Json.JsonValueKind]::Object) {
                    $names = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
                    foreach ($property in $Element.EnumerateObject()) {
                        if (-not $names.Add($property.Name)) { throw "Duplicate JSON field: $($property.Name)" }
                        & $visit $property.Value
                    }
                } elseif ($Element.ValueKind -eq [Text.Json.JsonValueKind]::Array) {
                    foreach ($item in $Element.EnumerateArray()) { & $visit $item }
                }
            }
            & $visit $document.RootElement
        } finally { $document.Dispose() }
        return ConvertFrom-Json -InputObject $json -DateKind String -Depth 60
    } catch { throw (New-CapJournalFailure 'JournalParse' $_.Exception.Message $_.Exception) }
}

function New-CapJournalBinding {
    [CmdletBinding()]
    param([string]$RunId, [string]$LeaseId, [string]$JobSha256, [string]$ModuleSha256,
        [string]$WorkerSha256, [string]$SupervisorSha256, [Parameter(Mandatory)]$Identity)
    Write-CapTrace -Command $MyInvocation.MyCommand.Name -Parameters $PSBoundParameters
    $null = [guid]::Parse($RunId)
    $null = [guid]::Parse($LeaseId)
    foreach ($hash in @($JobSha256, $ModuleSha256, $WorkerSha256, $SupervisorSha256)) {
        if ($hash -cnotmatch '\A[A-F0-9]{64}\z') { throw 'Journal binding requires exact source digests.' }
    }
    return [pscustomobject][ordered]@{
        runId = $RunId; leaseId = $LeaseId; jobSha256 = $JobSha256
        moduleSha256 = $ModuleSha256; workerSha256 = $WorkerSha256
        supervisorSha256 = $SupervisorSha256
        workerPid = [long]$Identity.Pid
        workerCreationFileTimeUtc = [long]$Identity.CreationFileTimeUtc
        workerImagePath = [IO.Path]::GetFullPath($Identity.ExpectedImagePath).ToUpperInvariant()
        workerExecutableSha256 = (Get-FileHash -LiteralPath $Identity.ExpectedImagePath -Algorithm SHA256).Hash
        workerParentPid = [long]$Identity.ParentPid
        workerSessionId = [long]$Identity.SessionId
        workerRole = [string]$Identity.Role
    }
}

function Assert-CapJournalBinding {
    param($Actual, $Expected)
    $fields = @{
        runId = [string]; leaseId = [string]; jobSha256 = [string]; moduleSha256 = [string]
        workerSha256 = [string]; supervisorSha256 = [string]; workerPid = [long]
        workerCreationFileTimeUtc = [long]; workerImagePath = [string]
        workerExecutableSha256 = [string]; workerParentPid = [long]; workerSessionId = [long]
        workerRole = [string]
    }
    try {
        Assert-CapDataRecord $Actual $fields 'Journal binding'
        if (@($Actual.PSObject.Properties).Count -ne $fields.Count) { throw 'Unexpected journal identity field.' }
        $null = [guid]::Parse($Actual.runId)
        $null = [guid]::Parse($Actual.leaseId)
        if ($Actual.workerPid -le 0 -or $Actual.workerCreationFileTimeUtc -le 0 -or
            $Actual.workerParentPid -le 0 -or $Actual.workerSessionId -lt 0 -or
            -not [IO.Path]::IsPathFullyQualified($Actual.workerImagePath)) {
            throw 'Invalid worker generation identity.'
        }
        foreach ($name in @('jobSha256','moduleSha256','workerSha256','supervisorSha256','workerExecutableSha256')) {
            if ($Actual.$name -cnotmatch '\A[A-F0-9]{64}\z') { throw "Invalid identity digest: $name" }
        }
        foreach ($name in $fields.Keys) {
            if ($Actual.$name -cne $Expected.$name) { throw "Journal identity differs: $name" }
        }
    } catch { throw (New-CapJournalFailure 'JournalIdentity' $_.Exception.Message $_.Exception) }
}

function New-CapJournalState {
    [CmdletBinding()]
    param([string]$Root, [string]$Directory, [Parameter(Mandatory)]$Binding,
        [Parameter(Mandatory)][AllowNull()]$DeadlineUtc, [string]$ObservationPath = '')
    Write-CapTrace -Command $MyInvocation.MyCommand.Name -Parameters $PSBoundParameters
    $normalizedDeadline = ConvertTo-CapUtcDateTime -Value $DeadlineUtc -Field 'Journal deadline'
    if ($normalizedDeadline -le [DateTime]::UtcNow) {
        throw (New-CapJournalFailure 'JournalExpired' 'Journal deadline reached before state initialization.')
    }
    $directoryPath = Assert-CapArtifactPath -Root $Root -Path $Directory
    if (-not ([IO.File]::GetAttributes($directoryPath) -band [IO.FileAttributes]::Directory)) {
        throw 'Journal requires an existing dedicated directory.'
    }
    if ($ObservationPath) {
        $ObservationPath = Assert-CapArtifactPath -Root $Root -Path $ObservationPath
    }
    Assert-CapJournalBinding $Binding $Binding
    return [pscustomobject]@{
        Root = [IO.Path]::GetFullPath($Root); Directory = $directoryPath; Binding = $Binding
        DeadlineUtc = $normalizedDeadline; ObservationPath = $ObservationPath
        HighestObserved = 0L; LastApplied = 0L; Sequence = 0L; PreviousHash = ('0' * 64)
        Published = [Collections.Generic.List[object]]::new()
        Accepted = [Collections.Generic.Dictionary[long,string]]::new()
        Terminal = $null; PublicationFailed = $false; FatalError = $null
    }
}

function Write-CapJournalObservation {
    param($State, [long]$Sequence, [int]$Attempt, [string]$Decision,
        [AllowNull()][string]$NativeError, $Transaction, [switch]$TerminalFailure)
    if (-not $State.ObservationPath) { return }
    $writeClock = [Diagnostics.Stopwatch]::StartNew()
    $Transaction.ObservationOrdinal++
    $ordinal = $Transaction.ObservationOrdinal
    $failureDecision = $Decision -cin @('OpenFailed','CopyFailed','FinalManifestOpenFailed','DeadlineExhausted')
    $durable = $Decision -cin @('CopyFailed','DeadlineExhausted') -or
        ($TerminalFailure -and $Decision -cin @('OpenFailed','FinalManifestOpenFailed'))
    try {
        $record = [ordered]@{
            runId = $State.Binding.runId; readerPid = $PID; sequence = $Sequence; attempt = $Attempt
            observationTransactionId = $Transaction.ObservationTransactionId
            observationOrdinal = $ordinal
            previousObservationWriteMs = $Transaction.LastCompletedObservationWriteMilliseconds
            previousObservationOrdinal = $Transaction.LastCompletedObservationOrdinal
            utc = [DateTime]::UtcNow.ToString('o')
            monotonicTimestamp = [Diagnostics.Stopwatch]::GetTimestamp()
            monotonicFrequency = [Diagnostics.Stopwatch]::Frequency
            nativeHresult = $NativeError; decision = $Decision
            deadlineUtc = $Transaction.DeadlineUtc.ToString('o'); retries = $Transaction.Retries
            openElapsedMilliseconds = $Transaction.OpenElapsedMilliseconds
            copyElapsedMilliseconds = $Transaction.CopyElapsedMilliseconds
            totalElapsedMilliseconds = $Transaction.Clock.Elapsed.TotalMilliseconds
        }
        if ($failureDecision) {
            $record.preOpenMs = if ($null -eq $Transaction.PreOpenElapsedMilliseconds) {
                $Transaction.Clock.Elapsed.TotalMilliseconds
            } else { $Transaction.PreOpenElapsedMilliseconds }
            $record.firstOpen = if ($null -eq $Transaction.PreOpenElapsedMilliseconds) { 'NOT_ATTEMPTED' } else { 'ATTEMPTED' }
        }
        $bytes = [Text.UTF8Encoding]::new($false).GetBytes(
            (ConvertTo-Json -InputObject $record -Compress -Depth 8) + "`n")
        $stream = [IO.File]::Open($State.ObservationPath, [IO.FileMode]::Append,
            [IO.FileAccess]::Write, [IO.FileShare]::Read)
        try {
            $stream.Write($bytes, 0, $bytes.Length)
            if ($durable) { $stream.Flush($true) } else { $stream.Flush() }
        }
        finally { $stream.Dispose() }
        $writeClock.Stop()
        $Transaction.LastCompletedObservationWriteMilliseconds = $writeClock.Elapsed.TotalMilliseconds
        $Transaction.LastCompletedObservationOrdinal = $ordinal
    } catch { throw (New-CapJournalFailure 'JournalObservationFailure' $_.Exception.Message $_.Exception) }
}

function Write-CapImmutableJson {
    [CmdletBinding()]
    param([string]$Root, [string]$Path, [Parameter(Mandatory)]$Value,
        [string]$TemporaryName = ('.cap-final-' + [guid]::NewGuid().ToString('N') + '.tmp'))
    Write-CapTrace -Command $MyInvocation.MyCommand.Name -Parameters $PSBoundParameters
    $path = Assert-CapArtifactPath -Root $Root -Path $Path
    if ($TemporaryName -cnotmatch '\A(?:\.cap-journal-[0-9]{6}-[0-9a-f]{32}|\.cap-final-[0-9a-f]{32})\.tmp\z') {
        throw (New-CapJournalFailure 'JournalNamespace' 'Invalid unpublished staging name.')
    }
    $temporary = Join-Path (Split-Path -Parent $path) $TemporaryName
    $bytes = [Text.UTF8Encoding]::new($false, $true).GetBytes(
        (ConvertTo-Json -InputObject $Value -Depth 60 -Compress))
    try {
        $stream = [IO.File]::Open($temporary, [IO.FileMode]::CreateNew,
            [IO.FileAccess]::Write, [IO.FileShare]::None)
        try { $stream.Write($bytes, 0, $bytes.Length); $stream.Flush($true) }
        finally { $stream.Dispose() }
        [IO.File]::Move($temporary, $path)
    } catch {
        $native = Get-CapJournalNativeError $_.Exception
        $class = if ($native -in @('80070050', '800700B7')) { 'SequenceConflict' } else { 'JournalPublicationFailure' }
        throw (New-CapJournalFailure $class "$path HRESULT=$native; staging artifact retained. $($_.Exception.Message)" $_.Exception)
    }
    return [pscustomobject]@{
        name = [IO.Path]::GetFileName($path); length = [long]$bytes.Length
        sha256 = [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData($bytes))
    }
}

function Publish-CapJournalSnapshot {
    [CmdletBinding()]
    param([Parameter(Mandatory)]$State,
        [ValidateSet('Bootstrap','Progress','Terminal')][string]$Kind,
        [Parameter(Mandatory)]$Value)
    Write-CapTrace -Command $MyInvocation.MyCommand.Name -Parameters $PSBoundParameters
    if ($State.PublicationFailed -or $null -ne $State.Terminal) {
        throw (New-CapJournalFailure 'JournalPublicationClosed' 'No publication after failure or Terminal.')
    }
    if ([DateTime]::UtcNow -ge $State.DeadlineUtc) {
        throw (New-CapJournalFailure 'JournalExpired' 'Publication deadline reached.')
    }
    $sequence = [long]($State.Sequence + 1)
    if ($sequence -gt 999999) { throw (New-CapJournalFailure 'SequenceConflict' 'Sequence overflow.') }
    $payload = [pscustomobject][ordered]@{
        binding = $State.Binding; sequence = $sequence; previousSequence = [long]$State.Sequence
        previousSha256 = $State.PreviousHash; kind = $Kind; data = $Value
    }
    $bytes = [Text.UTF8Encoding]::new($false, $true).GetBytes(
        (ConvertTo-Json -InputObject $payload -Depth 55 -Compress))
    $envelope = [ordered]@{
        schemaVersion = 2L; sequence = $sequence; payloadLength = [long]$bytes.Length
        payloadSha256 = [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData($bytes))
        payloadBase64 = [Convert]::ToBase64String($bytes)
    }
    $name = $sequence.ToString('D6', [Globalization.CultureInfo]::InvariantCulture) + '.json'
    try {
        $reference = Write-CapImmutableJson -Root $State.Root -Path (Join-Path $State.Directory $name) `
            -Value $envelope -TemporaryName ('.cap-journal-' + $sequence.ToString('D6') + '-' +
                [guid]::NewGuid().ToString('N') + '.tmp')
    } catch { $State.PublicationFailed = $true; throw }
    $reference | Add-Member -NotePropertyName sequence -NotePropertyValue $sequence
    $State.Sequence = $sequence
    $State.PreviousHash = $reference.sha256
    $State.Published.Add($reference)
    if ($Kind -ceq 'Terminal') { $State.Terminal = $reference }
    return $reference
}

function Get-CapJournalNames {
    param($State, [switch]$Final)
    $numbers = [Collections.Generic.Dictionary[long,string]]::new()
    try { $paths = @([IO.Directory]::EnumerateFileSystemEntries($State.Directory)) }
    catch { throw (New-CapJournalFailure 'JournalNamespace' $_.Exception.Message $_.Exception) }
    foreach ($path in $paths) {
        $name = [IO.Path]::GetFileName($path)
        if ($name -cmatch '\A(?:\.cap-journal-[0-9]{6}-[0-9a-f]{32}|\.cap-final-[0-9a-f]{32})\.tmp\z') {
            if ($Final) { throw (New-CapJournalFailure 'ResidualJournalArtifact' $path) }
            continue
        }
        try { $attributes = [IO.File]::GetAttributes($path) }
        catch {
            $class = if ((Get-CapJournalNativeError $_.Exception) -eq '80070005') { 'JournalAccessDenied' } else { 'JournalNamespace' }
            throw (New-CapJournalFailure $class $_.Exception.Message $_.Exception)
        }
        if ($name -cnotmatch '\A[0-9]{6}\.json\z' -or
            ($attributes -band ([IO.FileAttributes]::Directory -bor [IO.FileAttributes]::ReparsePoint))) {
            throw (New-CapJournalFailure 'JournalNamespace' "Noncanonical publication: $name")
        }
        $number = [long]::Parse($name.Substring(0, 6), [Globalization.CultureInfo]::InvariantCulture)
        if ($number -lt 1 -or -not $numbers.TryAdd($number, $name)) {
            throw (New-CapJournalFailure 'SequenceConflict' "Invalid or duplicate publication: $name")
        }
    }
    return ,$numbers
}

function New-CapJournalTransaction {
    param($State, [switch]$ManifestBudget)
    $createdUtc = [DateTime]::UtcNow
    $clock = [Diagnostics.Stopwatch]::StartNew()
    $remaining = [Math]::Max(0, [Math]::Min(1000.0, ($State.DeadlineUtc - $createdUtc).TotalMilliseconds))
    $ioDeadlineUtc = $createdUtc.AddMilliseconds($remaining)
    if ($ioDeadlineUtc -gt $State.DeadlineUtc) { $ioDeadlineUtc = $State.DeadlineUtc }
    return [pscustomobject]@{
        CreatedUtc = $createdUtc
        DeadlineUtc = $State.DeadlineUtc
        IoDeadlineUtc = if ($ManifestBudget) { $ioDeadlineUtc } else { $null }
        Clock = $clock
        IoClock = if ($ManifestBudget) { $clock } else { $null }
        BudgetMilliseconds = if ($ManifestBudget) { $remaining } else { 1000.0 }
        PreOpenElapsedMilliseconds = $null
        ObservationState = $State
        ObservationTransactionId = [guid]::NewGuid().ToString('N')
        ObservationOrdinal = 0L
        LastCompletedObservationWriteMilliseconds = $null
        LastCompletedObservationOrdinal = $null
        Retries = 0
        Attempts = [Collections.Generic.Dictionary[long,int]]::new()
        OpenElapsedMilliseconds = $null
        CopyElapsedMilliseconds = $null
    }
}

function Format-CapJournalPhaseTiming {
    param($Transaction)
    $open = if ($null -eq $Transaction.OpenElapsedMilliseconds) { 'UNOBSERVED' }
        else { $Transaction.OpenElapsedMilliseconds.ToString('F3', [Globalization.CultureInfo]::InvariantCulture) }
    $copy = if ($null -eq $Transaction.CopyElapsedMilliseconds) { 'UNOBSERVED' }
        else { $Transaction.CopyElapsedMilliseconds.ToString('F3', [Globalization.CultureInfo]::InvariantCulture) }
    $preOpen = if ($null -eq $Transaction.PreOpenElapsedMilliseconds) { $Transaction.Clock.Elapsed.TotalMilliseconds }
        else { $Transaction.PreOpenElapsedMilliseconds }
    $firstOpen = if ($null -eq $Transaction.PreOpenElapsedMilliseconds) { 'NOT_ATTEMPTED' } else { 'ATTEMPTED' }
    $observation = if ($null -eq $Transaction.LastCompletedObservationWriteMilliseconds) { 'UNOBSERVED' }
        else { $Transaction.LastCompletedObservationWriteMilliseconds.ToString('F3', [Globalization.CultureInfo]::InvariantCulture) }
    return "preOpenMs=$($preOpen.ToString('F3', [Globalization.CultureInfo]::InvariantCulture)) firstOpen=$firstOpen openMs=$open copyMs=$copy totalMs=$($Transaction.Clock.Elapsed.TotalMilliseconds.ToString('F3', [Globalization.CultureInfo]::InvariantCulture)) previousObservationWriteMs=$observation previousObservationOrdinal=$($Transaction.LastCompletedObservationOrdinal) observationTransactionId=$($Transaction.ObservationTransactionId)"
}

function Assert-CapJournalTime {
    param($Transaction, [long]$Sequence, [AllowNull()][string]$NativeError = $null, [switch]$Io)
    $hardExhausted = [DateTime]::UtcNow -ge $Transaction.DeadlineUtc
    $ioExhausted = $Io -and $null -ne $Transaction.IoClock -and (
        ($Transaction.IoClock.IsRunning -and [DateTime]::UtcNow -ge $Transaction.IoDeadlineUtc) -or
        $Transaction.IoClock.Elapsed.TotalMilliseconds -ge $Transaction.BudgetMilliseconds)
    if ($hardExhausted -or $ioExhausted) {
        $deadlineClass = if ($hardExhausted) { 'hard deadline/exhaustion' } else { 'I/O deadline/exhaustion' }
        $failure = New-CapJournalFailure 'JournalUnavailable' (
            "sequence=$Sequence HRESULT=$NativeError retries=$($Transaction.Retries); $deadlineClass, no late success. $(Format-CapJournalPhaseTiming $Transaction)")
        try {
            $attempt = if ($Transaction.Attempts.ContainsKey($Sequence)) { $Transaction.Attempts[$Sequence] } else { 0 }
            Write-CapJournalObservation $Transaction.ObservationState $Sequence $attempt 'DeadlineExhausted' $NativeError $Transaction
        } catch {
            $failure.Data['CapJournalObservationFailure'] = $_.Exception.ToString()
            [Console]::Error.WriteLine("JournalObservationFailure while reporting JournalUnavailable: $($_.Exception.Message)")
        }
        throw $failure
    }
}

function Read-CapJournalObject {
    param($State, [long]$Sequence, $Transaction, [switch]$Advance, [switch]$RetainStream)
    $native = $null
    while ($true) {
        Assert-CapJournalTime $Transaction $Sequence $native -Io
        if (-not $Transaction.Attempts.ContainsKey($Sequence)) { $Transaction.Attempts[$Sequence] = 0 }
        if ($Transaction.Attempts[$Sequence] -ge 8) {
            throw (New-CapJournalFailure 'JournalUnavailable' "sequence=$Sequence HRESULT=$native; eight Open attempts. $(Format-CapJournalPhaseTiming $Transaction)")
        }
        $name = $Sequence.ToString('D6', [Globalization.CultureInfo]::InvariantCulture) + '.json'
        $path = Join-Path $State.Directory $name
        $retained = $false
        Assert-CapJournalTime $Transaction $Sequence $native
        if ($null -eq $Transaction.IoClock) {
            $now = [DateTime]::UtcNow
            $Transaction.BudgetMilliseconds = [Math]::Max(0, [Math]::Min(1000.0,
                ($Transaction.DeadlineUtc - $now).TotalMilliseconds))
            $Transaction.IoDeadlineUtc = $now.AddMilliseconds($Transaction.BudgetMilliseconds)
            if ($Transaction.IoDeadlineUtc -gt $Transaction.DeadlineUtc) {
                $Transaction.IoDeadlineUtc = $Transaction.DeadlineUtc
            }
            $Transaction.IoClock = [Diagnostics.Stopwatch]::StartNew()
        } elseif (-not $Transaction.IoClock.IsRunning) {
            $now = [DateTime]::UtcNow
            $remaining = [Math]::Max(0, [Math]::Min(
                $Transaction.BudgetMilliseconds - $Transaction.IoClock.Elapsed.TotalMilliseconds,
                ($Transaction.DeadlineUtc - $now).TotalMilliseconds))
            $Transaction.IoDeadlineUtc = $now.AddMilliseconds($remaining)
            if ($Transaction.IoDeadlineUtc -gt $Transaction.DeadlineUtc) {
                $Transaction.IoDeadlineUtc = $Transaction.DeadlineUtc
            }
            $Transaction.IoClock.Start()
        }
        Assert-CapJournalTime $Transaction $Sequence $native -Io
        if ($null -eq $Transaction.PreOpenElapsedMilliseconds) {
            $Transaction.PreOpenElapsedMilliseconds = $Transaction.Clock.Elapsed.TotalMilliseconds
        }
        $Transaction.Attempts[$Sequence]++
        $attempt = $Transaction.Attempts[$Sequence]
        try {
            $openClock = [Diagnostics.Stopwatch]::StartNew()
            try {
                $stream = [IO.File]::Open($path, [IO.FileMode]::Open,
                    [IO.FileAccess]::Read, [IO.FileShare]::Read)
            } finally {
                $elapsed = $openClock.Elapsed.TotalMilliseconds
                $Transaction.OpenElapsedMilliseconds = if ($null -eq $Transaction.OpenElapsedMilliseconds) { $elapsed }
                    else { $Transaction.OpenElapsedMilliseconds + $elapsed }
            }
        } catch {
            $native = Get-CapJournalNativeError $_.Exception
            $terminalFailure = $native -notin @('80070002','80070003','80070020','80070021') -or
                $Transaction.Retries -ge 7
            Write-CapJournalObservation $State $Sequence $attempt 'OpenFailed' $native $Transaction `
                -TerminalFailure:$terminalFailure
            if ($native -notin @('80070002','80070003','80070020','80070021')) {
                $class = if ($native -eq '80070005') { 'JournalAccessDenied' } else { 'JournalOpenFailure' }
                throw (New-CapJournalFailure $class "sequence=$Sequence HRESULT=$native" $_.Exception)
            }
            if ($Transaction.Retries -ge 7) {
                throw (New-CapJournalFailure 'JournalUnavailable' "sequence=$Sequence HRESULT=$native; global retry limit. $(Format-CapJournalPhaseTiming $Transaction)")
            }
            $Transaction.Retries++
            Assert-CapJournalTime $Transaction $Sequence $native -Io
            $remaining = [Math]::Min(($Transaction.IoDeadlineUtc - [DateTime]::UtcNow).TotalMilliseconds,
                $Transaction.BudgetMilliseconds - $Transaction.IoClock.Elapsed.TotalMilliseconds)
            if ($remaining -gt 0) { Start-Sleep -Milliseconds ([int][Math]::Min(100, [Math]::Floor($remaining))) }
            Assert-CapJournalTime $Transaction $Sequence $native -Io
            if ($Advance) {
                $names = Get-CapJournalNames $State
                foreach ($number in $names.Keys) { $State.HighestObserved = [Math]::Max($State.HighestObserved, $number) }
                $Sequence = [Math]::Max($Sequence, $State.HighestObserved)
            }
            continue
        }
        try {
            $buffer = [IO.MemoryStream]::new()
            try {
                $copyClock = [Diagnostics.Stopwatch]::StartNew()
                try { $stream.CopyTo($buffer); $bytes = $buffer.ToArray() }
                finally {
                    $elapsed = $copyClock.Elapsed.TotalMilliseconds
                    $Transaction.CopyElapsedMilliseconds = if ($null -eq $Transaction.CopyElapsedMilliseconds) { $elapsed }
                        else { $Transaction.CopyElapsedMilliseconds + $elapsed }
                }
            } catch {
                Write-CapJournalObservation $State $Sequence $attempt 'CopyFailed' (Get-CapJournalNativeError $_.Exception) $Transaction
                throw
            }
            finally { $buffer.Dispose() }
            $Transaction.IoClock.Stop()
            Assert-CapJournalTime $Transaction $Sequence -Io
            $envelope = ConvertFrom-CapJournalBytes $bytes
            try {
                Assert-CapDataRecord $envelope @{ schemaVersion = [long]; sequence = [long]
                    payloadLength = [long]; payloadSha256 = [string]; payloadBase64 = [string] } 'Journal envelope'
                if (@($envelope.PSObject.Properties).Count -ne 5 -or $envelope.schemaVersion -ne 2 -or
                    $envelope.sequence -ne $Sequence) { throw 'Envelope version/name/sequence mismatch.' }
                $payloadBytes = [Convert]::FromBase64String($envelope.payloadBase64)
                if ([Convert]::ToBase64String($payloadBytes) -cne $envelope.payloadBase64) {
                    throw 'Noncanonical payload base64.'
                }
            } catch { throw (New-CapJournalFailure 'JournalSchema' $_.Exception.Message $_.Exception) }
            if ($payloadBytes.Length -ne $envelope.payloadLength -or
                [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData($payloadBytes)) -cne $envelope.payloadSha256) {
                throw (New-CapJournalFailure 'JournalHash' "Payload hash/length differs at $Sequence.")
            }
            $payload = ConvertFrom-CapJournalBytes $payloadBytes
            try {
                Assert-CapDataRecord $payload @{ binding = [pscustomobject]; sequence = [long]
                    previousSequence = [long]; previousSha256 = [string]; kind = [string]; data = [pscustomobject] } 'Journal payload'
                if (@($payload.PSObject.Properties).Count -ne 6 -or
                    $payload.previousSha256 -cnotmatch '\A[A-F0-9]{64}\z' -or
                    $payload.kind -cnotin @('Bootstrap','Progress','Terminal')) { throw 'Invalid journal payload schema.' }
                Assert-CapDataRecord $payload.data @{ entries = [array] } 'Journal entries'
            } catch { throw (New-CapJournalFailure 'JournalSchema' $_.Exception.Message $_.Exception) }
            Assert-CapJournalBinding $payload.binding $State.Binding
            if ($payload.sequence -ne $Sequence -or $payload.previousSequence -ne ($Sequence - 1)) {
                throw (New-CapJournalFailure 'SequenceGap' "Predecessor/sequence mismatch at $Sequence.")
            }
            Assert-CapJournalTime $Transaction $Sequence
            $reference = [pscustomobject]@{
                sequence = $Sequence; name = $name; length = [long]$bytes.Length
                sha256 = [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData($bytes))
            }
            Write-CapJournalObservation $State $Sequence $attempt 'ReadVerified' $null $Transaction
            Assert-CapJournalTime $Transaction $Sequence
            $result = [pscustomobject]@{ Reference = $reference; Payload = $payload; Stream = $null }
            if ($RetainStream) { $result.Stream = $stream; $retained = $true }
            return $result
        } finally { if (-not $retained) { $stream.Dispose() } }
    }
}

function Read-CapJournalSnapshot {
    [CmdletBinding()]
    param([Parameter(Mandatory)]$State)
    Write-CapTrace -Command $MyInvocation.MyCommand.Name -Parameters $PSBoundParameters
    if ($null -ne $State.FatalError) { throw $State.FatalError }
    try {
        $transaction = New-CapJournalTransaction $State
        Assert-CapJournalTime $transaction $State.HighestObserved
        $names = Get-CapJournalNames $State
        foreach ($number in $names.Keys) { $State.HighestObserved = [Math]::Max($State.HighestObserved, $number) }
        if ($State.HighestObserved -eq 0) {
            return [pscustomobject]@{ State = 'PendingFirstPublication'; Snapshot = $null; HashChainVerified = $false }
        }
        while ($true) {
            $snapshot = Read-CapJournalObject $State $State.HighestObserved $transaction -Advance
            $names = Get-CapJournalNames $State
            foreach ($number in $names.Keys) { $State.HighestObserved = [Math]::Max($State.HighestObserved, $number) }
            # A later publication belongs to the next supervisor poll. Chasing a moving head can
            # discard multiple verified monotonic snapshots until this transaction exhausts.
            for ($number = 1L; $number -le $snapshot.Reference.sequence; $number++) {
                if (-not $names.ContainsKey($number)) {
                    $null = Read-CapJournalObject $State $number $transaction
                }
            }
            Assert-CapJournalTime $transaction $snapshot.Reference.sequence
            if ($snapshot.Reference.sequence -lt $State.LastApplied) {
                throw (New-CapJournalFailure 'SequenceRegression' 'Cannot apply older journal state.')
            }
            if ($State.Accepted.ContainsKey($snapshot.Reference.sequence) -and
                $State.Accepted[$snapshot.Reference.sequence] -cne $snapshot.Reference.sha256) {
                throw (New-CapJournalFailure 'JournalHash' 'An accepted immutable publication changed.')
            }
            $State.Accepted[$snapshot.Reference.sequence] = $snapshot.Reference.sha256
            $State.LastApplied = $snapshot.Reference.sequence
            Write-CapJournalObservation $State $snapshot.Reference.sequence `
                $transaction.Attempts[$snapshot.Reference.sequence] 'AcceptedLiveSequenceOnly' $null $transaction
            Assert-CapJournalTime $transaction $snapshot.Reference.sequence
            return [pscustomobject]@{ State = 'Published'; Snapshot = $snapshot; HashChainVerified = $false }
        }
    } catch { $State.FatalError = $_.Exception; throw }
}

function Assert-CapJournalReference {
    param($Reference, [switch]$Numbered)
    try {
        Assert-CapDataRecord $Reference @{ name = [string]; length = [long]; sha256 = [string] } 'Journal reference'
        $expectedProperties = if ($Numbered) { 4 } else { 3 }
        if (@($Reference.PSObject.Properties).Count -ne $expectedProperties) { throw 'Unexpected byte reference field.' }
        if ($Reference.length -le 0 -or $Reference.sha256 -cnotmatch '\A[A-F0-9]{64}\z' -or
            [IO.Path]::GetFileName($Reference.name) -cne $Reference.name -or
            $Reference.name.Contains(':')) { throw 'Noncanonical byte reference.' }
        if ($Numbered) {
            Assert-CapDataRecord $Reference @{ sequence = [long] } 'Numbered reference'
            if ($Reference.sequence -lt 1 -or $Reference.sequence -gt 999999 -or
                $Reference.name -cne ($Reference.sequence.ToString('D6') + '.json')) {
                throw 'Numbered reference differs from its sequence.'
            }
        }
    } catch { throw (New-CapJournalFailure 'JournalSchema' $_.Exception.Message $_.Exception) }
}

function Format-CapJournalFinalRecord {
    [CmdletBinding()]
    param($Binding, $Manifest, $Terminal)
    Write-CapTrace -Command $MyInvocation.MyCommand.Name -Parameters $PSBoundParameters
    Assert-CapJournalReference $Manifest
    Assert-CapJournalReference $Terminal -Numbered
    $record = [ordered]@{ schemaVersion = 2L; binding = $Binding; manifest = $Manifest; terminal = $Terminal }
    $bytes = [Text.UTF8Encoding]::new($false).GetBytes(
        (ConvertTo-Json -InputObject $record -Depth 15 -Compress))
    return 'CAP_JOURNAL_FINAL_V2 ' + [Convert]::ToBase64String($bytes)
}

function Read-CapJournalFinalRecord {
    [CmdletBinding()]
    param([string]$Stdout, $Binding)
    Write-CapTrace -Command $MyInvocation.MyCommand.Name -Parameters $PSBoundParameters
    $lines = @([regex]::Split($Stdout, '\r?\n') | Where-Object { -not [string]::IsNullOrWhiteSpace($_) })
    $records = @($lines | Where-Object { $_.StartsWith('CAP_JOURNAL_FINAL', [StringComparison]::Ordinal) })
    if ($records.Count -ne 1 -or $lines[-1] -cne $records[0] -or
        $records[0] -cnotmatch '\ACAP_JOURNAL_FINAL_V2 ([A-Za-z0-9+/]+={0,2})\z') {
        throw (New-CapJournalFailure 'JournalFinalRecord' 'Missing, duplicate, partial or nonfinal stdout binding.')
    }
    try {
        $encoded = $records[0].Substring('CAP_JOURNAL_FINAL_V2 '.Length)
        $bytes = [Convert]::FromBase64String($encoded)
        if ([Convert]::ToBase64String($bytes) -cne $encoded) { throw 'Noncanonical final base64.' }
        $record = ConvertFrom-CapJournalBytes $bytes
        Assert-CapDataRecord $record @{ schemaVersion = [long]; binding = [pscustomobject]
            manifest = [pscustomobject]; terminal = [pscustomobject] } 'Final binding'
        if ($record.schemaVersion -ne 2 -or @($record.PSObject.Properties).Count -ne 4) { throw 'Final binding schema differs.' }
        Assert-CapJournalBinding $record.binding $Binding
        Assert-CapJournalReference $record.manifest
        Assert-CapJournalReference $record.terminal -Numbered
        if ((Format-CapJournalFinalRecord $Binding $record.manifest $record.terminal) -cne $records[0]) {
            throw 'Final record is not the canonical compact encoding.'
        }
        return $record
    } catch { throw (New-CapJournalFailure 'JournalFinalRecord' $_.Exception.Message $_.Exception) }
}

function Read-CapJournalFinalProof {
    [CmdletBinding()]
    param([Parameter(Mandatory)]$State, [string]$OutputDirectory,
        [Parameter(Mandatory)]$Record, [switch]$RetainStreams)
    Write-CapTrace -Command $MyInvocation.MyCommand.Name -Parameters $PSBoundParameters
    if ($null -ne $State.FatalError) { throw $State.FatalError }
    Assert-CapJournalBinding $Record.binding $State.Binding
    Assert-CapJournalReference $Record.terminal -Numbered
    Assert-CapJournalReference $Record.manifest
    if ($State.HighestObserved -gt $Record.terminal.sequence) {
        throw (New-CapJournalFailure 'PostTerminalPublication' 'Observed floor exceeds final binding.')
    }
    $transaction = New-CapJournalTransaction $State -ManifestBudget
    Assert-CapJournalTime $transaction $Record.terminal.sequence -Io
    $manifestPath = Assert-CapArtifactPath -Root $State.Root -Path (Join-Path $OutputDirectory $Record.manifest.name)
    $stream = $null
    $held = [Collections.Generic.List[IO.Stream]]::new()
    $keepStreams = $false
    try {
        $stream = Open-CapJournalManifestStream $State $manifestPath $transaction $Record.terminal.sequence
        $held.Add($stream)
        $memory = [IO.MemoryStream]::new()
        try {
            $copyClock = [Diagnostics.Stopwatch]::StartNew()
            try { $stream.CopyTo($memory); $bytes = $memory.ToArray() }
            finally {
                $elapsed = $copyClock.Elapsed.TotalMilliseconds
                $transaction.CopyElapsedMilliseconds = if ($null -eq $transaction.CopyElapsedMilliseconds) { $elapsed }
                    else { $transaction.CopyElapsedMilliseconds + $elapsed }
            }
        } finally { $memory.Dispose() }
        $transaction.IoClock.Stop()
        Assert-CapJournalTime $transaction $Record.terminal.sequence -Io
        if ($bytes.Length -ne $Record.manifest.length -or
            [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData($bytes)) -cne $Record.manifest.sha256) {
            throw (New-CapJournalFailure 'JournalHash' 'Final manifest bytes differ.')
        }
        $manifest = ConvertFrom-CapJournalBytes $bytes
        Assert-CapDataRecord $manifest @{ journal = [pscustomobject]; status = [string]
            ownedProcesses = [array]; ownedProcessSurvivors = [array]
            pendingLaunchesRemaining = [array]; cleanupFailures = [array] } 'Final manifest'
        Assert-CapDataRecord $manifest.journal @{ protocolVersion = [long]; binding = [pscustomobject]
            terminal = [pscustomobject]; published = [array]; directory = [string] } 'Final journal inventory'
        Assert-CapJournalBinding $manifest.journal.binding $State.Binding
        if ($manifest.journal.protocolVersion -ne 2 -or $manifest.status -cnotin @('COMPLETE','FAILED') -or
            $manifest.journal.directory -ine $State.Directory -or
            (ConvertTo-Json $manifest.journal.terminal -Compress) -cne (ConvertTo-Json $Record.terminal -Compress)) {
            throw (New-CapJournalFailure 'JournalFinalBinding' 'Terminal manifest binding differs.')
        }
        Assert-CapJournalTime $transaction $Record.terminal.sequence
        $names = Get-CapJournalNames $State -Final
        $published = @($manifest.journal.published)
        if (@($names.Keys | Where-Object { $_ -gt $Record.terminal.sequence }).Count -ne 0) {
            throw (New-CapJournalFailure 'PostTerminalPublication' 'Publication above exact terminal sequence.')
        }
        if ($published.Count -ne $Record.terminal.sequence -or $names.Count -ne $published.Count) {
            throw (New-CapJournalFailure 'SequenceGap' 'Final inventory has missing or extra publications.')
        }
        $previous = '0' * 64
        $terminal = $null
        for ($index = 0; $index -lt $published.Count; $index++) {
            $reference = $published[$index]
            Assert-CapJournalReference $reference -Numbered
            $number = [long]($index + 1)
            if ($reference.sequence -ne $number -or -not $names.ContainsKey($number)) {
                throw (New-CapJournalFailure 'SequenceGap' 'Final inventory is not exactly contiguous.')
            }
            $object = Read-CapJournalObject $State $number (New-CapJournalTransaction $State) -RetainStream
            $held.Add($object.Stream)
            if ($object.Reference.sha256 -cne $reference.sha256 -or $object.Reference.length -ne $reference.length -or
                $object.Payload.previousSha256 -cne $previous) {
                throw (New-CapJournalFailure 'JournalHash' "Final predecessor chain or bytes differ at $number.")
            }
            if (($number -eq 1 -and $object.Payload.kind -cne 'Bootstrap') -or
                ($number -gt 1 -and $object.Payload.kind -ceq 'Bootstrap')) {
                throw (New-CapJournalFailure 'JournalSchema' 'Bootstrap position differs.')
            }
            if ($number -lt $Record.terminal.sequence -and $object.Payload.kind -ceq 'Terminal') {
                throw (New-CapJournalFailure 'PostTerminalPublication' 'A publication follows an earlier Terminal.')
            }
            $previous = $object.Reference.sha256
            $terminal = $object
        }
        if ($null -eq $terminal -or $terminal.Payload.kind -cne 'Terminal' -or
            $terminal.Reference.sha256 -cne $Record.terminal.sha256 -or
            $terminal.Reference.length -ne $Record.terminal.length) {
            throw (New-CapJournalFailure 'JournalFinalBinding' 'Exact Terminal snapshot missing.')
        }
        $data = $terminal.Payload.data
        Assert-CapDataRecord $data @{ entries = [array]; ownedProcesses = [array]; outcome = [string]
            ownedProcessSurvivors = [array]; pendingLaunchesRemaining = [array]; cleanupFailures = [array] } 'Terminal cleanup'
        if ($data.outcome -cne $manifest.status -or
            (ConvertTo-Json $data.ownedProcesses -Depth 15 -Compress) -cne
                (ConvertTo-Json $manifest.ownedProcesses -Depth 15 -Compress) -or
            (ConvertTo-Json $data.ownedProcessSurvivors -Depth 12 -Compress) -cne
                (ConvertTo-Json $manifest.ownedProcessSurvivors -Depth 12 -Compress) -or
            (ConvertTo-Json $data.pendingLaunchesRemaining -Depth 12 -Compress) -cne
                (ConvertTo-Json $manifest.pendingLaunchesRemaining -Depth 12 -Compress) -or
            (ConvertTo-Json $data.cleanupFailures -Depth 12 -Compress) -cne
                (ConvertTo-Json $manifest.cleanupFailures -Depth 12 -Compress)) {
            throw (New-CapJournalFailure 'JournalFinalBinding' 'Manifest and terminal cleanup differ.')
        }
        $processKeys = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
        $entryKeys = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
        foreach ($process in $data.ownedProcesses) {
            Assert-CapDataRecord $process @{ pid = [long]; creationFileTimeUtc = [long]; expectedImagePath = [string]
                role = [string]; parentPid = [long]; sessionId = [long]; kernelExited = [bool]
                stdoutEof = [bool]; stderrEof = [bool]; streamOwnerPid = [long]
                streamOwnerCreationFileTimeUtc = [long] } 'Owned process receipt'
            $fileOutput = $process.PSObject.Properties['outputKind'] -and $process.outputKind -ceq 'OWNED_FILES_JOB'
            if (-not $process.kernelExited -or
                (-not $fileOutput -and (-not $process.stdoutEof -or -not $process.stderrEof)) -or
                ($fileOutput -and ($process.stdoutEof -or $process.stderrEof))) {
                throw (New-CapJournalFailure 'JournalCleanupUnproven' 'Kernel exit or owning-stream EOF is unproved.')
            }
            if ($process.pid -le 0 -or $process.creationFileTimeUtc -le 0 -or
                ($process.parentPid -le 0 -and -not $fileOutput) -or
                $process.sessionId -lt 0 -or $process.streamOwnerPid -le 0 -or
                $process.streamOwnerCreationFileTimeUtc -le 0 -or -not [IO.Path]::IsPathFullyQualified($process.expectedImagePath)) {
                throw (New-CapJournalFailure 'JournalIdentity' 'Invalid cleanup generation identity.')
            }
            if (-not $processKeys.Add("$($process.pid):$($process.creationFileTimeUtc):$($process.role)")) {
                throw (New-CapJournalFailure 'JournalCleanupUnproven' 'Duplicate owned process receipt.')
            }
            $owners = @($data.ownedProcesses | Where-Object {
                $_.pid -eq $process.streamOwnerPid -and
                $_.creationFileTimeUtc -eq $process.streamOwnerCreationFileTimeUtc -and
                $_.streamOwnerPid -eq $_.pid
            })
            if ($owners.Count -ne 1) {
                throw (New-CapJournalFailure 'JournalCleanupUnproven' 'Owning managed-root streams are unbound.')
            }
            if ($fileOutput) {
                $owner = $owners[0]
                Assert-CapDataRecord $process @{ jobId = [string] } 'Owned job member'
                Assert-CapDataRecord $owner @{ outputProof = [pscustomobject] } 'Owned job launcher'
                $outputProof = $owner.outputProof
                if ($outputProof.jobId -cne $process.jobId -or
                    $outputProof.launcherPid -ne $owner.pid -or
                    $outputProof.launcherCreationFileTimeUtc -ne $owner.creationFileTimeUtc) {
                    throw (New-CapJournalFailure 'JournalCleanupUnproven' 'Job output owner generation differs.')
                }
                foreach ($outputStream in @(Assert-CapJobOutputProof -Root $State.Root -Proof $outputProof -RetainStreams)) {
                    $held.Add($outputStream)
                }
            }
            if ($process.PSObject.Properties['outputProof']) {
                if ($process.outputProof.launcherPid -ne $process.pid -or
                    $process.outputProof.launcherCreationFileTimeUtc -ne $process.creationFileTimeUtc -or
                    $process.streamOwnerPid -ne $process.pid -or
                    $process.streamOwnerCreationFileTimeUtc -ne $process.creationFileTimeUtc) {
                    throw (New-CapJournalFailure 'JournalCleanupUnproven' 'Output proof is not bound to its raw-pipe launcher root.')
                }
                foreach ($outputStream in @(Assert-CapJobOutputProof -Root $State.Root -Proof $process.outputProof -RetainStreams)) {
                    $held.Add($outputStream)
                }
            }
        }
        foreach ($entry in $data.entries) {
            Assert-CapDataRecord $entry @{ pid = [long]; creationFileTimeUtc = [long]; role = [string]
                expectedImagePath = [string]; expectedParentPid = [long]; expectedSessionId = [long] } 'Registered generation'
            $matches = @($data.ownedProcesses | Where-Object {
                $_.pid -eq $entry.pid -and $_.creationFileTimeUtc -eq $entry.creationFileTimeUtc -and
                $_.role -ceq $entry.role -and $_.expectedImagePath -ieq $entry.expectedImagePath -and
                $_.parentPid -eq $entry.expectedParentPid -and $_.sessionId -eq $entry.expectedSessionId
            })
            if ($matches.Count -ne 1) { throw (New-CapJournalFailure 'JournalCleanupUnproven' 'Registered generation lacks exact cleanup receipt.') }
            $null = $entryKeys.Add("$($entry.pid):$($entry.creationFileTimeUtc):$($entry.role)")
        }
        if (-not $entryKeys.SetEquals($processKeys)) {
            throw (New-CapJournalFailure 'JournalCleanupUnproven' 'Owned and registered generation inventories differ.')
        }
        $namesAfter = Get-CapJournalNames $State -Final
        if ($namesAfter.Count -ne $names.Count -or
            @($namesAfter.Keys | Where-Object { -not $names.ContainsKey($_) }).Count -ne 0) {
            throw (New-CapJournalFailure 'PostTerminalPublication' 'Namespace changed after final inventory.')
        }
        if ([DateTime]::UtcNow -ge $State.DeadlineUtc) {
            throw (New-CapJournalFailure 'JournalUnavailable' 'Final inventory exceeded cleanup hard deadline.')
        }
        $result = [pscustomobject]@{
            Manifest = $manifest; Terminal = $terminal; Record = $Record; Inventory = $published
            HeldStreams = @(); HashChainVerified = $true
        }
        if ($RetainStreams) { $result.HeldStreams = @($held.ToArray()); $keepStreams = $true }
        return $result
    } finally { if (-not $keepStreams) { foreach ($item in $held) { $item.Dispose() } } }
}

function Read-CapNumberedSeedProof {
    [CmdletBinding()]
    param([string]$Root, [Parameter(Mandatory)]$Reference, [string]$JobSha256,
        [string]$ModuleSha256, [string]$WorkerSha256, [DateTime]$DeadlineUtc)
    Write-CapTrace -Command $MyInvocation.MyCommand.Name -Parameters $PSBoundParameters
    if ($Reference -isnot [pscustomobject] -or -not $Reference.PSObject.Properties['protocolVersion'] -or
        $Reference.protocolVersion -ne 2) {
        throw (New-CapJournalFailure 'LegacyJournalProtocol' 'Exact numbered terminal proof is required.')
    }
    Assert-CapDataRecord $Reference @{ directory = [string]; outputDirectory = [string]
        binding = [pscustomobject]; record = [pscustomobject] } 'Numbered seed proof'
    if ($Reference.directory.EndsWith('.json', [StringComparison]::OrdinalIgnoreCase) -or
        $Reference.binding.jobSha256 -cne $JobSha256 -or
        $Reference.binding.moduleSha256 -cne $ModuleSha256 -or
        $Reference.binding.workerSha256 -cne $WorkerSha256) {
        throw (New-CapJournalFailure 'JournalIdentity' 'Seed proof layout or exact source binding differs.')
    }
    $state = New-CapJournalState -Root $Root -Directory $Reference.directory `
        -Binding $Reference.binding -DeadlineUtc $DeadlineUtc
    $proof = Read-CapJournalFinalProof -State $state -OutputDirectory $Reference.outputDirectory -Record $Reference.record
    if ($proof.Manifest.status -cne 'COMPLETE' -or $proof.Terminal.Payload.data.ownedProcessSurvivors.Count -ne 0 -or
        $proof.Terminal.Payload.data.pendingLaunchesRemaining.Count -ne 0 -or
        $proof.Terminal.Payload.data.cleanupFailures.Count -ne 0) {
        throw (New-CapJournalFailure 'JournalCleanupUnproven' 'Seed proof is not a completed clean terminal.')
    }
    return $proof
}

function Open-CapJournalManifestStream {
    param($State, [string]$Path, $Transaction, [long]$Sequence)
    $native = $null
    for ($attempt = 1; $attempt -le 8; $attempt++) {
        Assert-CapJournalTime $Transaction $Sequence $native -Io
        if ($null -eq $Transaction.PreOpenElapsedMilliseconds) {
            $Transaction.PreOpenElapsedMilliseconds = $Transaction.Clock.Elapsed.TotalMilliseconds
        }
        try {
            return [IO.File]::Open($Path, [IO.FileMode]::Open, [IO.FileAccess]::Read, [IO.FileShare]::Read)
        } catch {
            $native = Get-CapJournalNativeError $_.Exception
            $terminalFailure = $native -notin @('80070002','80070003','80070020','80070021') -or
                $Transaction.Retries -ge 7 -or $attempt -ge 8
            Write-CapJournalObservation $State $Sequence $attempt 'FinalManifestOpenFailed' $native $Transaction `
                -TerminalFailure:$terminalFailure
            if ($native -notin @('80070002','80070003','80070020','80070021')) {
                throw (New-CapJournalFailure 'JournalOpenFailure' "Final manifest HRESULT=$native" $_.Exception)
            }
            if ($Transaction.Retries -ge 7) { break }
            $Transaction.Retries++
            Assert-CapJournalTime $Transaction $Sequence $native -Io
            $remaining = [Math]::Min(($Transaction.IoDeadlineUtc - [DateTime]::UtcNow).TotalMilliseconds,
                $Transaction.BudgetMilliseconds - $Transaction.IoClock.Elapsed.TotalMilliseconds)
            if ($remaining -gt 0) { Start-Sleep -Milliseconds ([int][Math]::Min(100, [Math]::Floor($remaining))) }
        }
    }
    throw (New-CapJournalFailure 'JournalUnavailable' "Final manifest sequence=$Sequence HRESULT=$native; retry limit.")
}

function Assert-CapNoWorkerTransientArtifacts {
    [CmdletBinding()]
    param([string[]]$Directories)
    Write-CapTrace -Command $MyInvocation.MyCommand.Name -Parameters $PSBoundParameters
    if ($Directories.Count -eq 0) { throw 'Worker artifact inventory requires explicit roots.' }
    $files = [Collections.Generic.List[string]]::new()
    $pending = [Collections.Generic.Stack[string]]::new()
    foreach ($directory in $Directories) { $pending.Push($directory) }
    while ($pending.Count -gt 0) {
        $directory = $pending.Pop()
        if ([IO.File]::GetAttributes($directory) -band [IO.FileAttributes]::ReparsePoint) {
            throw (New-CapJournalFailure 'JournalNamespace' "Reparse-point inventory root: $directory")
        }
        foreach ($path in [IO.Directory]::EnumerateFileSystemEntries($directory)) {
            $attributes = [IO.File]::GetAttributes($path)
            if ($attributes -band [IO.FileAttributes]::ReparsePoint) {
                throw (New-CapJournalFailure 'JournalNamespace' "Reparse-point artifact preserved: $path")
            }
            if ($attributes -band [IO.FileAttributes]::Directory) { $pending.Push($path) }
            else {
                $files.Add($path)
                if ($path.EndsWith('.tmp', [StringComparison]::OrdinalIgnoreCase) -or
                    $path.EndsWith('.partial', [StringComparison]::OrdinalIgnoreCase) -or
                    $path.EndsWith('.partial.json', [StringComparison]::OrdinalIgnoreCase)) {
                    throw (New-CapJournalFailure 'ResidualJournalArtifact' "$path retained, never deleted.")
                }
            }
        }
    }
    if ($files.Count -eq 0) { throw 'Worker artifact inventory is empty; cannot prove an executed run.' }
    return @($files.ToArray())
}

Export-ModuleMember -Function @(
    'Get-CapAdvisoryExclusionDiagnostic',
    'Test-CapFunctionalWireJob','Get-CapFunctionalWireStatePlan','Get-CapFunctionalWirePlacement',
    'Get-UiaReadonlyEndpointsDecision','Read-UiaReadonlyEdgeEndpoints',
    'Get-CapWireTargetBinding','Assert-CapWireTargetBinding','Get-CapWireTargetObservation',
    'Resolve-CapOwnedSheet','Initialize-CapUiaClient','Get-CapOwnedWindowStructure','Get-CapOwnedWindowHierarchy','Assert-CapWireTargetStable','Get-CapWireAlgorithmPreflight',
    'Get-CapMatchedSceneNames','Get-CapMatchedFocusedSceneNames','Get-CapMatchedFocusedClassification',
    'Get-CapMatchedCapturePlan',
    'Get-CapActionWindowBindings','Assert-CapActionWindowBindings',
    'Assert-CapFocusedPrelaunchPaths',
    'Assert-CapMatchedFixture','Get-CapMatchedAutomationId',
    'Get-CapMatchedVisibleTabIndexes','Get-CapMatchedTabObservation','Get-CapMatchedChromeControlObservation',
    'Assert-CapRestartEvidence','Initialize-CapMatchedProxy',
    'Read-CapRestartTranscript','Assert-CapMatchedManifest','Get-CapMatchedBackendSource',
    'Get-CapDSceneNames',
    'Assert-CapDFixture',
    'Get-CapDLayoutPath',
    'Test-CapDSessionCommand',
    'Get-CapDGeometry',
    'Get-CapDObservation',
    'Get-CapDPeerFrames',
    'Get-CapBPeerSource', 'Get-CapDPeerSource',
    'Start-CapJobLauncher',
    'Release-CapJobLauncher',
    'Wait-CapJobTarget',
    'Get-CapJobMembers',
    'Close-CapJobLauncher',
    'Assert-CapJobOutputProof',
    'New-CapJournalBinding',
    'New-CapJournalState',
    'Publish-CapJournalSnapshot',
    'Read-CapJournalSnapshot',
    'Write-CapImmutableJson',
    'Format-CapJournalFinalRecord',
    'Read-CapJournalFinalRecord',
    'Read-CapJournalFinalProof',
    'Read-CapNumberedSeedProof',
    'Assert-CapNoWorkerTransientArtifacts',
    'Set-CapTracePath',
    'Write-CapTrace',
    'Write-CapTerminalSelectorRefusal',
    'Wait-CapAutomationElement','Get-CapActionDeadline',
    'Get-CapTraceFailures',
    'Assert-CapArtifactPath',
    'Assert-CapZmxLeasePath',
    'Assert-CapFixtureMapping',
    'Read-CapBoundJson',
    'Assert-CapDataRecord',
    'Assert-CapJobIdentity','Assert-CapFocusedJobIdentity',
    'Assert-CapSceneContract',
    'Assert-CapDescendantLifetime',
    'Test-CapGraphAppRootRole',
    'Resolve-CapAutomationCandidate',
    'Get-CapActionSpec',
    'Find-CapAutomationElement',
    'Get-CapDirectChildren',
    'Get-CapActionObservations',
    'Get-CapGraphActionObservations',
    'Assert-CapRootProcess',
    'Assert-CapUiaProcessIds',
    'Invoke-CapAction',
    'Get-CapLogicalZoomEvidence',
    'Get-CapPrimaryPhysicalWorkArea',
    'Measure-CapZoom',
    'Get-CapGraphCodeWindowIdentity',
    'Assert-CapDpiWindowIdentity',
    'Get-CapDpiGeometry',
    'Assert-CapMatchedDpiImage',
    'Get-CapWindowMetrics',
    'Set-CapWindowPosition',
    'Find-CapTopLevelWindow',
    'Capture-CapWindow',
    'Get-CapProcessIdentity',
    'Read-CapProcessAccess',
    'Read-CapProcessSnapshot',
    'Read-CapProcessMetadataState',
    'Resolve-CapAttestationDisposition',
    'Get-CapCurrentMetadata',
    'Assert-CapMetadataRecord',
    'Assert-CapProcessIdentity',
    'Stop-CapManagedProcess',
    'Wait-CapManagedProcess',
    'Test-CapManagedProcessRollback',
    'Start-CapManagedProcess',
    'Get-CapPendingLaunches',
    'Get-CapExcludedDescendants',
    'Resolve-CapPendingLaunches',
    'Get-CapOwnedDescendants',
    'Test-CapNativeBindings',
    'Get-CapRequiredNativeBindingNames',
    'Test-CapPipeUnserved',
    'Test-CapFixtureIsolation',
    'Get-CapLeaseWindow',
    'Get-CapAuthorizedWorkerDeadline'
)
