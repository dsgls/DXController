//=============================================================================
// PlayerSetupNavController — gamepad nav for MenuScreenPlayerSetup.
//
// The screen mixes the choices[] pattern with a hand-built name field, and
// its choices are created in an order that is not their visual one:
// ClassChoice and TeamChoice are created first but sit at the bottom
// (y=120, side by side), ConnectionChoice (y=54) and HelpChoice (y=81)
// above them, and the PlayerNameEditor edit field (y=27) at the top.
// OptionsNavController's D-pad walk assumes creation order is visual
// order, so this controller sorts the collected choices by position
// (top to bottom, left to right) and gives the name field the stop above
// them all:
//
//   Name → Connection → Help → Class → Team → [action bar] → (wrap) Name
//
//   D-pad down  — the next stop, wrapping Name→Connection…; from the last
//                 stop into the action bar when the screen has one.
//   D-pad up    — the previous stop; from the first choice to the name
//                 field (not the action bar — the field sits above every
//                 choice); from the name field, up wraps into the action
//                 bar when there is one, else to the last choice.
//   D-pad L/R   — cycles the focused choice's value (OptionsNavController).
//   A           — the name field: the on-screen keyboard on it, its stock
//                 filterString; a choice: presses its action button.
//   B           — back (the root window's Escape, as every screen), which
//                 saves the name (MenuUIWindow's VirtualKeyPressed).
//
// The name field is not a MenuUIChoice, so it stays out of the choices[]
// array; bOnName tracks it. SetFocus on the field puts engine focus there,
// so a physical keyboard types into it while it is focused (as
// NewGameNavController does for the new game's name). MenuUIEditWindow is
// not in HasStockFocusCue, so the overlay frame is the field's cue.
//
// EInputKey is not in scope from Object subclasses: A = 200.
//=============================================================================
class PlayerSetupNavController extends OptionsNavController;

// The Player Name field, collected on Attach; None when the screen lacks
// one (defensive — every stock MenuScreenPlayerSetup has it).
var MenuUIEditWindow nameEditor;

// True while the name field holds focus, in place of a choices[] index.
var bool bOnName;

function InitFocus()
{
    local MenuScreenPlayerSetup s;

    // Attach runs as the screen is added to the root, before its
    // InitWindow has built the field or the choices: then there is
    // nothing to focus, and `focused` stays None so the root's Tick
    // retries InitFocus once the screen is built.
    s = MenuScreenPlayerSetup(screen);
    if (s == None || s.PlayerNameEditor == None)
        return;

    // Collect in creation order, then sort into visual order before the
    // first focus lands (Super.InitFocus would focus the first-enabled in
    // creation order — Class, the screen's bottom-left).
    CollectChoices();
    SortChoices();

    nameEditor = s.PlayerNameEditor;

    if (nameEditor != None)
    {
        bOnName = True;
        focusIndex = -1;
        SetFocus(nameEditor);
    }
    else
    {
        focusIndex = FindFirstEnabled();
        if (focusIndex >= 0)
            focused = choices[focusIndex];
        else
            focused = None;
        SyncChoiceEngineFocus();
    }
    class'DXControllerDebug'.static.NavLog("DXC-NAV INIT playersetup name=" $ string(bOnName));
}

// Insertion sort by y, then x: the walk then follows the screen top to
// bottom, left to right, whatever order the screen created its choices in.
function SortChoices()
{
    local int i, j;
    local MenuUIChoice w;

    for (i = 1; i < choiceCount; i++)
    {
        w = choices[i];
        j = i - 1;
        while (j >= 0
            && (choices[j].y > w.y
                || (choices[j].y == w.y && choices[j].x > w.x)))
        {
            choices[j + 1] = choices[j];
            j--;
        }
        choices[j + 1] = w;
    }
}

function bool HandleDPad(int dx, int dy)
{
    // Down from the action bar wraps to the name field, the topmost stop
    // (Super would land on the first choice, skipping the field).
    if (bInActionBar && dy > 0 && nameEditor != None)
    {
        bInActionBar = false;
        bOnName = True;
        focusIndex = -1;
        SetFocus(nameEditor);
        class'DXControllerDebug'.static.NavLog(
            "DXC-NAV FOCUS playersetup exit-ab → name");
        return true;
    }

    if (bOnName)
    {
        if (dy > 0)
        {
            // Leave the field for the first choice below it.
            bOnName = False;
            focusIndex = FindFirstEnabled();
            if (focusIndex >= 0)
                focused = choices[focusIndex];
            else
                focused = None;
            SyncChoiceEngineFocus();
            class'DXControllerDebug'.static.NavLog(
                "DXC-NAV FOCUS playersetup exit-name idx=" $ string(focusIndex));
            return true;
        }
        if (dy < 0)
        {
            // Up from the field wraps into the action bar when the screen
            // has one, else to the last choice.
            if (!EnterActionBar())
            {
                focusIndex = FindLastEnabled();
                if (focusIndex >= 0)
                    focused = choices[focusIndex];
                else
                    focused = None;
                SyncChoiceEngineFocus();
            }
            bOnName = False;
            class'DXControllerDebug'.static.NavLog(
                "DXC-NAV FOCUS playersetup name → wrap");
            return true;
        }
        return true;        // L/R on the field: consumed (the keyboard types)
    }

    // Up from the first choice goes to the name field, not the action bar
    // (the field sits above every choice).
    if (dy < 0 && !bInActionBar && nameEditor != None
        && focusIndex == FindFirstEnabled())
    {
        bOnName = True;
        focusIndex = -1;
        SetFocus(nameEditor);
        class'DXControllerDebug'.static.NavLog(
            "DXC-NAV FOCUS playersetup → name");
        return true;
    }

    return Super.HandleDPad(dx, dy);
}

function bool HandleActivate(byte button)
{
    // A = IK_Joy1 = 200. On the name field: the on-screen keyboard.
    if (button == 200 && bOnName)
    {
        OpenNameKeyboard();
        return true;
    }
    return Super.HandleActivate(button);
}

// The name keyboard edits the field in place through the EditWindow
// natives; there is no commit step — the screen saves the field's text
// when it is left (Escape, Enter, or an OK button).
function OpenNameKeyboard()
{
    local MenuScreenPlayerSetup s;
    local ControllerRootWindow root;

    s = MenuScreenPlayerSetup(screen);
    if (s == None || s.PlayerNameEditor == None || screen == None)
        return;
    root = ControllerRootWindow(screen.GetRootWindow());
    if (root == None)
        return;
    // The field's own stock filter, as vanilla hands it SetFilter.
    root.OpenKeyboard(s.PlayerNameEditor, screen, "ENTER NAME", s.FilterString);
    class'DXControllerDebug'.static.NavLog("DXC-NAV ACTIVATE playersetup kbd-open");
}

function Detach()
{
    bOnName = False;
    nameEditor = None;
    Super.Detach();
}

function BuildHints()
{
    if (bOnName)
        AddHint("a", "Edit name");
    else
        AddHint("a", "Select");
    AddHint("b", "Back");
}

defaultproperties
{
    bAllowRepeat=True
}