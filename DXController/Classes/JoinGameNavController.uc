//=============================================================================
// JoinGameNavController — gamepad nav for MenuScreenJoinGame and its two
// concrete subclasses, MenuScreenJoinInternet and MenuScreenJoinLan.
//
// The screen is built by hand rather than from choices[]: a server list
// (ServerList, a MenuUIListWindow), an address field (IPWindow), three
// MenuUIChoiceButtons (Host, Join, Refresh) and three filter checkboxes.
// Its own ListSelectionChanged copies the focused server's address into
// IPWindow, and HandleJoinGame joins what IPWindow holds.
//
// Regions, walked with the D-pad:
//   List     — up/down walks the server rows (with edge wrap); right steps
//              to the buttons. A joins the focused server.
//   Buttons  — up/down walks Host / Join / Refresh / the address field /
//              the three filters; left goes back to the list. A presses
//              the focused button, toggles a filter, or opens the on-screen
//              keyboard on the address field.
//   X        — Refresh from anywhere.
//   Y        — the on-screen keyboard on the address field, from anywhere.
//   B        — back (the root window's Escape, as every screen).
//=============================================================================
class JoinGameNavController extends MenuNavController;

const REGION_List    = 0;
const REGION_Buttons = 1;

var int region;

// The right-hand column in visual order: the three buttons, then the
// address field, then the filters (built in InitFocus; None skipped).
var Window column[8];
var int    columnCount;
var int    columnIdx;

function InitFocus()
{
    local MenuScreenJoinGame s;

    s = MenuScreenJoinGame(screen);
    // Attach runs as the screen is added to the root, before its
    // InitWindow has built the buttons and the list: nothing to focus
    // yet, and bFocusInitDone stays false so the root's Tick retries.
    if (s == None || s.HostButton == None || s.ServerList == None)
        return;

    columnCount = 0;
    AddColumn(s.HostButton);
    AddColumn(s.JoinButton);
    AddColumn(s.RefreshButton);
    AddColumn(s.IPWindow);
    AddColumn(s.chkShowGameTypeOne);
    AddColumn(s.chkShowGameTypeTwo);
    AddColumn(s.chkShowAllGameTypes);

    // The list when it has servers, else the column's first sensitive one
    // (Host: an empty browser still offers to host a game).
    if (s.ServerList != None && s.ServerList.GetNumRows() > 0)
        EnterList(s);
    else
        EnterColumn(0);
    bFocusInitDone = true;
}

function AddColumn(Window w)
{
    if (w == None || columnCount >= ArrayCount(column))
        return;
    column[columnCount] = w;
    columnCount++;
}

function bool Usable(Window w)
{
    return w != None && w.bIsSensitive && w.IsVisible();
}

function EnterList(MenuScreenJoinGame s)
{
    region = REGION_List;
    focused = s.ServerList;
    s.SetFocusWindow(s.ServerList);
    if (s.ServerList.GetFocusRow() < 0 && s.ServerList.GetNumRows() > 0)
        s.ServerList.SetRow(s.ServerList.IndexToRowId(0), True, True);
    focusIndex = s.ServerList.RowIdToIndex(s.ServerList.GetFocusRow());
    class'DXControllerDebug'.static.NavLog("DXC-NAV FOCUS join region=list row=" $ string(focusIndex));
}

// The column's first usable entry at or after idx (wrapping), focused.
function EnterColumn(int idx)
{
    local int i, n;

    if (columnCount == 0)
        return;
    region = REGION_Buttons;
    n = idx;
    for (i = 0; i < columnCount; i++)
    {
        if (Usable(column[n]))
        {
            columnIdx = n;
            SetFocus(column[n]);
            class'DXControllerDebug'.static.NavLog("DXC-NAV FOCUS join region=column idx=" $ string(columnIdx));
            return;
        }
        n = (n + 1) % columnCount;
    }
}

function bool HandleDPad(int dx, int dy)
{
    local MenuScreenJoinGame s;
    local int prev, cur, i, step, n;

    s = MenuScreenJoinGame(screen);
    if (s == None)
        return true;

    if (region == REGION_List)
    {
        if (dx > 0)
        {
            EnterColumn(0);
            return true;
        }
        if (dy == 0 || s.ServerList == None || s.ServerList.GetNumRows() <= 0)
            return true;
        prev = s.ServerList.GetFocusRow();
        if (dy > 0)
            s.ServerList.MoveRow(MOVELIST_Down, True, True);
        else
            s.ServerList.MoveRow(MOVELIST_Up, True, True);
        cur = s.ServerList.GetFocusRow();
        if (cur == prev)
        {
            if (dy > 0)
                s.ServerList.MoveRow(MOVELIST_Home, True, True);
            else
                s.ServerList.MoveRow(MOVELIST_End, True, True);
        }
        focusIndex = s.ServerList.RowIdToIndex(s.ServerList.GetFocusRow());
        class'DXControllerDebug'.static.NavLog("DXC-NAV FOCUS join list row=" $ string(focusIndex));
        return true;
    }

    // The column
    if (dx < 0 && s.ServerList != None && s.ServerList.GetNumRows() > 0)
    {
        EnterList(s);
        return true;
    }
    if (dy == 0)
        return true;
    if (dy > 0) step = 1; else step = -1;
    n = columnIdx;
    for (i = 0; i < columnCount; i++)
    {
        n = (n + step + columnCount) % columnCount;
        if (Usable(column[n]))
        {
            columnIdx = n;
            SetFocus(column[n]);
            class'DXControllerDebug'.static.NavLog("DXC-NAV FOCUS join column idx=" $ string(columnIdx));
            return true;
        }
    }
    return true;
}

function bool HandleActivate(byte button)
{
    local MenuScreenJoinGame s;
    local Window w;

    s = MenuScreenJoinGame(screen);
    if (s == None)
        return true;

    // X = IK_Joy3 = 202: Refresh, from anywhere
    if (button == 202)
    {
        if (Usable(s.RefreshButton))
            s.RefreshButton.PressButton();
        return true;
    }
    // Y = IK_Joy4 = 203: the address field's keyboard, from anywhere
    if (button == 203)
    {
        OpenAddressKeyboard(s);
        return true;
    }
    // A = IK_Joy1 = 200
    if (button != 200)
        return true;

    if (region == REGION_List)
    {
        // The row's address is in IPWindow (ListSelectionChanged); Join
        // takes it, as the screen's own Enter does
        if (s.ServerList != None && s.ServerList.GetNumRows() > 0)
            s.HandleJoinGame();
        return true;
    }

    w = column[columnIdx];
    if (w == s.IPWindow)
        OpenAddressKeyboard(s);
    else if (MenuUICheckboxWindow(w) != None)
        MenuUICheckboxWindow(w).SetToggle(!MenuUICheckboxWindow(w).GetToggle());
    else if (MenuUIActionButtonWindow(w) != None && Usable(w))
        MenuUIActionButtonWindow(w).PressButton();
    return true;
}

function OpenAddressKeyboard(MenuScreenJoinGame s)
{
    local ControllerRootWindow root;

    if (s.IPWindow == None)
        return;
    root = ControllerRootWindow(screen.GetRootWindow());
    if (root == None)
        return;
    root.OpenKeyboard(s.IPWindow, screen, "SERVER ADDRESS", s.FilterString);
    class'DXControllerDebug'.static.NavLog("DXC-NAV ACTIVATE join kbd-open");
}

// The address typed: Join's sensitivity follows the field, as the
// screen's own TextChanged sets it.
function KeyboardClosed()
{
    local MenuScreenJoinGame s;

    s = MenuScreenJoinGame(screen);
    if (s != None && s.JoinButton != None && s.IPWindow != None)
        s.JoinButton.SetSensitivity(s.IPWindow.GetText() != "");
}

// The list draws its own row highlight; the column's buttons their
// stock cue. The overlay frames the address field and the filters.
function bool GetFocusedRect(out float x, out float y, out float w, out float h)
{
    if (region == REGION_List)
        return false;
    if (MenuUIActionButtonWindow(focused) != None)
        return false;
    return Super.GetFocusedRect(x, y, w, h);
}

function BuildHints()
{
    if (region == REGION_List)
        AddHint("a", "Join");
    else
        AddHint("a", "Select");
    AddHint("x", "Refresh");
    AddHint("y", "Address");
    AddHint("b", "Back");
}

defaultproperties
{
    bAllowRepeat=True
}
