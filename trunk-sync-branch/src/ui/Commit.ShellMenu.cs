using System;
using System.Collections.Generic;
using System.Drawing;
using System.Runtime.InteropServices;
using System.Windows.Forms;

namespace SvnModuleMerge
{
    public sealed class CommitChangesList : ListView
    {
        private const int LvmGetGroupState = 0x1000 + 92;
        private const int LvmGetGroupRect = 0x1000 + 98;
        private const int LvmSetGroupInfo = 0x1000 + 147;
        private const int LvmGetGroupInfoByIndex = 0x1000 + 153;
        private const uint GroupHeader = 0x1, GroupId = 0x10, GroupState = 0x4, Collapsed = 0x1;
        private bool groupMouseDown;

        // LVGROUP up to uAlign, the last field needed to read the ID and set state.
        [StructLayout(LayoutKind.Sequential)]
        private struct GroupInfo
        {
            public uint Size, Mask;
            public IntPtr Header;
            public int HeaderLength;
            public IntPtr Footer;
            public int FooterLength, Id;
            public uint StateMask, State, Align;
        }

        [StructLayout(LayoutKind.Sequential)]
        private struct GroupRect
        {
            public int Left, Top, Right, Bottom;
        }

        [DllImport("user32.dll")]
        private static extern IntPtr SendMessage(IntPtr window, int message, IntPtr value, IntPtr data);

        [DllImport("user32.dll")]
        private static extern IntPtr SendMessage(IntPtr window, int message, IntPtr value, ref GroupInfo data);

        [DllImport("user32.dll")]
        private static extern IntPtr SendMessage(IntPtr window, int message, IntPtr value, ref GroupRect data);

        public CommitChangesList() { DoubleBuffered = true; }

        private int GetNativeGroupId(ListViewGroup group)
        {
            int index = Groups.IndexOf(group);
            if (index < 0 || !IsHandleCreated) return -1;
            var info = new GroupInfo { Size = (uint)Marshal.SizeOf(typeof(GroupInfo)), Mask = GroupId };
            return SendMessage(Handle, LvmGetGroupInfoByIndex, (IntPtr)index, ref info) == IntPtr.Zero ? -1 : info.Id;
        }

        public bool IsGroupCollapsed(ListViewGroup group)
        {
            int id = GetNativeGroupId(group);
            return id >= 0 && SendMessage(Handle, LvmGetGroupState, (IntPtr)id, (IntPtr)Collapsed) != IntPtr.Zero;
        }

        public void SetGroupCollapsed(ListViewGroup group, bool collapsed)
        {
            int id = GetNativeGroupId(group);
            if (id < 0) return;
            // ListViewGroup.Header recreates the handle in .NET Framework and
            // resets every group's native state. Update only the clicked group.
            string header = (collapsed ? "\u25b8  " : "\u25be  ") + (string)group.Tag;
            IntPtr headerText = Marshal.StringToHGlobalUni(header);
            try
            {
                var info = new GroupInfo
                {
                    Size = (uint)Marshal.SizeOf(typeof(GroupInfo)), Mask = GroupHeader | GroupState,
                    Header = headerText, HeaderLength = header.Length,
                    StateMask = Collapsed, State = collapsed ? Collapsed : 0
                };
                SendMessage(Handle, LvmSetGroupInfo, (IntPtr)id, ref info);
            }
            finally
            {
                Marshal.FreeHGlobal(headerText);
            }
        }

        public Rectangle GetGroupHeaderBounds(ListViewGroup group)
        {
            int id = GetNativeGroupId(group);
            var rect = new GroupRect { Top = 1 }; // LVGGR_HEADER
            return id < 0 || SendMessage(Handle, LvmGetGroupRect, (IntPtr)id, ref rect) == IntPtr.Zero
                ? Rectangle.Empty : Rectangle.FromLTRB(rect.Left, rect.Top, rect.Right, rect.Bottom);
        }

        public ListViewGroup FindGroupHeader(Point point)
        {
            if (ShowGroups)
                foreach (ListViewGroup group in Groups)
                    if (GetGroupHeaderBounds(group).Contains(point)) return group;
            return null;
        }

        protected override void WndProc(ref Message message)
        {
            const int WmRightDown = 0x204, WmRightUp = 0x205, WmRightDoubleClick = 0x206, WmLeftDoubleClick = 0x203;
            const int WmLeftDown = 0x201, WmLeftUp = 0x202;
            if (message.Msg == WmLeftDown || message.Msg == WmLeftDoubleClick)
            {
                long position = message.LParam.ToInt64();
                var point = new Point((short)position, (short)(position >> 16));
                var group = FindGroupHeader(point);
                groupMouseDown = group != null;
                if (groupMouseDown)
                {
                    if (message.Msg == WmLeftDown) SetGroupCollapsed(group, !IsGroupCollapsed(group));
                    return;
                }
            }
            if (message.Msg == WmLeftUp && groupMouseDown)
            {
                groupMouseDown = false;
                return;
            }
            // Leave selection to the context-menu handler. The native right-down
            // handler can collapse a multi-selection before MouseUp is raised.
            if (message.Msg == WmRightDown || message.Msg == WmRightDoubleClick) return;
            if (message.Msg == WmRightUp || message.Msg == WmLeftDoubleClick)
            {
                long position = message.LParam.ToInt64();
                int x = (short)position;
                int y = (short)(position >> 16);
                if (message.Msg == WmRightUp)
                {
                    Focus();
                    OnMouseUp(new MouseEventArgs(MouseButtons.Right, 1, x, y, 0));
                    return;
                }
                if ((HitTest(x, y).Location & ListViewHitTestLocations.StateImage) == 0)
                {
                    OnMouseDoubleClick(new MouseEventArgs(MouseButtons.Left, 2, x, y, 0));
                    return;
                }
            }
            base.WndProc(ref message);
        }
    }

    public static class ShellMenu
    {
        [ComImport, Guid("000214E6-0000-0000-C000-000000000046"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
        private interface IShellFolder
        {
            // The first seven IShellFolder slots precede GetUIObjectOf.
            void ParseDisplayName();
            void EnumObjects();
            void BindToObject();
            void BindToStorage();
            void CompareIDs();
            void CreateViewObject();
            void GetAttributesOf();
            [PreserveSig]
            int GetUIObjectOf(IntPtr owner, uint count,
                [In, MarshalAs(UnmanagedType.LPArray, SizeParamIndex = 1)] IntPtr[] children,
                ref Guid iid, IntPtr reserved, [MarshalAs(UnmanagedType.Interface)] out IContextMenu menu);
        }

        [ComImport, Guid("000214E4-0000-0000-C000-000000000046"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
        private interface IContextMenu
        {
            [PreserveSig] int QueryContextMenu(IntPtr menu, uint index, uint first, uint last, uint flags);
            [PreserveSig] int InvokeCommand(ref InvokeCommandInfo info);
        }

        [ComImport, Guid("000214F4-0000-0000-C000-000000000046"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
        private interface IContextMenu2
        {
            void QueryContextMenu();
            void InvokeCommand();
            void GetCommandString();
            [PreserveSig] int HandleMenuMsg(uint message, IntPtr wParam, IntPtr lParam);
        }

        [ComImport, Guid("BCFCE0A0-EC17-11D0-8D10-00A0C90F2719"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
        private interface IContextMenu3
        {
            void QueryContextMenu();
            void InvokeCommand();
            void GetCommandString();
            void HandleMenuMsg();
            [PreserveSig] int HandleMenuMsg2(uint message, IntPtr wParam, IntPtr lParam, out IntPtr result);
        }

        [StructLayout(LayoutKind.Sequential)]
        private struct InvokeCommandInfo
        {
            public uint Size;
            public uint Mask;
            public IntPtr Owner;
            public IntPtr Verb;
            public IntPtr Parameters;
            public IntPtr Directory;
            public int Show;
            public uint HotKey;
            public IntPtr Icon;
        }

        private sealed class MenuMessages : NativeWindow, IDisposable
        {
            private readonly IntPtr shellPopup;
            private readonly string[] paths;
            private readonly IntPtr[] items;
            private IShellFolder parent;
            private IContextMenu context;
            private IContextMenu2 menu2;
            private IContextMenu3 menu3;
            public Exception LoadError { get; private set; }

            public MenuMessages(IntPtr owner, IntPtr shellPopup, string[] paths)
            {
                this.shellPopup = shellPopup;
                this.paths = paths;
                items = new IntPtr[paths.Length];
                AssignHandle(owner);
            }

            private void LoadShellCommands()
            {
                var children = new IntPtr[paths.Length];
                for (int i = 0; i < paths.Length; i++)
                {
                    uint attributes;
                    Marshal.ThrowExceptionForHR(SHParseDisplayName(paths[i], IntPtr.Zero, out items[i], 0, out attributes));
                    children[i] = ILFindLastID(items[i]);
                }
                // Keep the absolute PIDLs alive while the menu uses their child IDs.
                Guid folderIid = typeof(IShellFolder).GUID;
                Marshal.ThrowExceptionForHR(SHBindToParent(items[0], ref folderIid, out parent, out children[0]));
                Guid menuIid = typeof(IContextMenu).GUID;
                Marshal.ThrowExceptionForHR(parent.GetUIObjectOf(Handle, (uint)children.Length, children, ref menuIid, IntPtr.Zero, out context));
                if (!DeleteMenu(shellPopup, 0, MfByPosition)) throw new System.ComponentModel.Win32Exception();
                Marshal.ThrowExceptionForHR(context.QueryContextMenu(shellPopup, 0, FirstShellCommand, LastShellCommand, 0));
                menu3 = context as IContextMenu3;
                if (menu3 == null) menu2 = context as IContextMenu2;
            }

            private static bool IsInTree(IntPtr root, IntPtr candidate)
            {
                if (root == IntPtr.Zero || candidate == IntPtr.Zero) return false;
                if (root == candidate) return true;
                int count = GetMenuItemCount(root);
                for (int i = 0; i < count; i++)
                    if (IsInTree(GetSubMenu(root, i), candidate)) return true;
                return false;
            }

            protected override void WndProc(ref Message message)
            {
                const int WmInitMenuPopup = 0x117, WmDrawItem = 0x2B, WmMeasureItem = 0x2C, WmMenuChar = 0x120;
                if (message.Msg == WmInitMenuPopup && shellPopup != IntPtr.Zero && message.WParam == shellPopup && context == null)
                {
                    try { LoadShellCommands(); }
                    catch (Exception error)
                    {
                        LoadError = error;
                        EndMenu();
                        return;
                    }
                }
                bool menuMessage = (message.Msg == WmInitMenuPopup && IsInTree(shellPopup, message.WParam)) ||
                    ((message.Msg == WmDrawItem || message.Msg == WmMeasureItem) && message.WParam == IntPtr.Zero);
                if (menu3 != null && (menuMessage || (message.Msg == WmMenuChar && IsInTree(shellPopup, message.LParam))))
                {
                    IntPtr result;
                    if (menu3.HandleMenuMsg2((uint)message.Msg, message.WParam, message.LParam, out result) == 0)
                    {
                        message.Result = result;
                        return;
                    }
                }
                if (menu2 != null && menuMessage &&
                    menu2.HandleMenuMsg((uint)message.Msg, message.WParam, message.LParam) == 0)
                {
                    message.Result = IntPtr.Zero;
                    return;
                }
                base.WndProc(ref message);
            }

            public void Invoke(uint command)
            {
                var info = new InvokeCommandInfo
                {
                    Size = (uint)Marshal.SizeOf(typeof(InvokeCommandInfo)),
                    Owner = Handle,
                    Verb = (IntPtr)(command - FirstShellCommand),
                    Show = 1
                };
                Marshal.ThrowExceptionForHR(context.InvokeCommand(ref info));
            }

            public void Dispose()
            {
                ReleaseHandle();
                if (context != null) Marshal.ReleaseComObject(context);
                if (parent != null) Marshal.ReleaseComObject(parent);
                foreach (IntPtr item in items)
                    if (item != IntPtr.Zero) Marshal.FreeCoTaskMem(item);
            }
        }

        private const uint MfGrayed = 1, MfPopup = 0x10, MfSeparator = 0x800, MfByPosition = 0x400;
        private const uint FirstShellCommand = 0x4000, LastShellCommand = 0x7FFF;

        [DllImport("shell32.dll", CharSet = CharSet.Unicode)]
        private static extern int SHParseDisplayName(string name, IntPtr bindContext, out IntPtr item, uint attributes, out uint result);

        [DllImport("shell32.dll")]
        private static extern int SHBindToParent(IntPtr item, ref Guid iid,
            [MarshalAs(UnmanagedType.Interface)] out IShellFolder parent, out IntPtr child);

        [DllImport("shell32.dll")]
        private static extern IntPtr ILFindLastID(IntPtr item);

        [DllImport("user32.dll", SetLastError = true)]
        private static extern IntPtr CreatePopupMenu();

        [DllImport("user32.dll")]
        private static extern bool DestroyMenu(IntPtr menu);

        [DllImport("user32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
        private static extern bool AppendMenu(IntPtr menu, uint flags, IntPtr id, string label);

        [DllImport("user32.dll", SetLastError = true)]
        private static extern bool DeleteMenu(IntPtr menu, uint position, uint flags);

        [DllImport("user32.dll")]
        private static extern int GetMenuItemCount(IntPtr menu);

        [DllImport("user32.dll")]
        private static extern IntPtr GetSubMenu(IntPtr menu, int position);

        [DllImport("user32.dll")]
        private static extern bool EndMenu();

        [DllImport("user32.dll")]
        private static extern uint TrackPopupMenuEx(IntPtr menu, uint flags, int x, int y, IntPtr owner, IntPtr parameters);

        private static void AppendItems(IntPtr menu, ToolStripItemCollection items, ToolStripItem shellItem,
            List<ToolStripItem> commands, ref IntPtr shellPopup)
        {
            foreach (ToolStripItem item in items)
            {
                uint flags = item.Enabled ? 0 : MfGrayed;
                var dropdown = item as ToolStripDropDownItem;
                if (item == shellItem || (dropdown != null && dropdown.HasDropDownItems))
                {
                    IntPtr child = CreatePopupMenu();
                    if (child == IntPtr.Zero) throw new System.ComponentModel.Win32Exception();
                    if (!AppendMenu(menu, flags | MfPopup, child, item.Text))
                    {
                        var error = new System.ComponentModel.Win32Exception();
                        DestroyMenu(child);
                        throw error;
                    }
                    if (item == shellItem)
                    {
                        shellPopup = child;
                        // A placeholder lets Windows open the submenu and notify us before drawing it.
                        if (!AppendMenu(child, MfGrayed, IntPtr.Zero, "…")) throw new System.ComponentModel.Win32Exception();
                    }
                    else AppendItems(child, dropdown.DropDownItems, shellItem, commands, ref shellPopup);
                }
                else if (item is ToolStripSeparator)
                {
                    if (!AppendMenu(menu, MfSeparator, IntPtr.Zero, null)) throw new System.ComponentModel.Win32Exception();
                }
                else
                {
                    commands.Add(item);
                    if (commands.Count >= FirstShellCommand) throw new InvalidOperationException("Too many context menu commands.");
                    if (!AppendMenu(menu, flags, (IntPtr)commands.Count, item.Text)) throw new System.ComponentModel.Win32Exception();
                }
            }
        }

        public static void ShowFileMenu(IntPtr owner, Point position, ToolStripItemCollection items, ToolStripItem shellItem, string[] paths)
        {
            IntPtr menu = CreatePopupMenu();
            if (menu == IntPtr.Zero) throw new System.ComponentModel.Win32Exception();
            var commands = new List<ToolStripItem>();
            IntPtr shellPopup = IntPtr.Zero;
            MenuMessages messages = null;
            ToolStripItem selected = null;
            try
            {
                AppendItems(menu, items, shellItem, commands, ref shellPopup);
                messages = new MenuMessages(owner, shellPopup, paths);
                const uint TpmReturnCommand = 0x100, TpmRightButton = 0x2;
                uint command = TrackPopupMenuEx(menu, TpmReturnCommand | TpmRightButton, position.X, position.Y, owner, IntPtr.Zero);
                if (messages.LoadError != null) throw messages.LoadError;
                if (command >= FirstShellCommand && command <= LastShellCommand)
                {
                    messages.Invoke(command);
                    selected = shellItem;
                }
                else if (command > 0 && command <= commands.Count) selected = commands[(int)command - 1];
            }
            finally
            {
                DestroyMenu(menu);
                if (messages != null) messages.Dispose();
            }
            if (selected != null) selected.PerformClick();
        }
    }
}
