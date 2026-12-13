//=============================================================================
// HostGameNavController — gamepad nav for MenuScreenHostNet and
// MenuScreenHostLan.
//
// The Host screens are MenuScreenHostGame subclasses built from the
// choices[] pattern (the game type, victory type and value, the map and
// the rest), which OptionsNavController drives: D-pad up/down walks the
// choices, L/R cycles the focused one's value, A presses it, and down
// past the last choice enters the bottom action bar.
//
// The one deviation from the options family: the bar's primary is the
// screen's own begin-host button, whose key is "BEGINHOST" — MenuScreenHostGame's
// ProcessAction hook. Where it sits in actionButtons[] is the screen's
// defaultproperties' business, and ActionBarNav's slot-1-primary
// convention is not guaranteed there, so entering the bar prefers that
// button by key wherever it sits, falling back to the convention when it
// is absent or insensitive.
//
// Everything else — the hint legend, the focus overlay, B as back — is
// OptionsNavController's.
//=============================================================================
class HostGameNavController extends OptionsNavController;

function bool EnterActionBar()
{
    local MenuUIActionButtonWindow hostBtn;
    local int i;

    class'ActionBarNav'.static.CollectButtons(
        MenuUIWindow(screen), actionBtns, actionBtnCount);
    if (actionBtnCount == 0)
        return false;

    hostBtn = class'ActionBarNav'.static.FindByKey(
        MenuUIWindow(screen), "BEGINHOST");
    if (hostBtn != None && hostBtn.bIsSensitive)
    {
        for (i = 0; i < actionBtnCount; i++)
        {
            if (actionBtns[i] == hostBtn)
            {
                bInActionBar = true;
                actionBtnIdx = i;
                SetFocus(actionBtns[i]);
                class'DXControllerDebug'.static.NavLog(
                    "DXC-NAV FOCUS host enter-ab idx=" $ string(i));
                return true;
            }
        }
    }
    return Super.EnterActionBar();
}