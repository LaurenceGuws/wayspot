-- Deterministic default presentation. The host supplies only coarse state.
local lock = require("wayspot.lock")
local layout = require("wattle.layout")
local box = require("wattle.box")
local text = require("wattle.text")
local button = require("wattle.button")

return lock.new { view = function()
    local w, h = lock.size()
    local frame = lock.state()
    local root = { width=w, height=h, fill=0x10131e }
    -- A tiny or newly configured output can always receive an opaque cover.
    if w < 144 or h < 180 then
        return box.new(root)
    end
    local state, feedback = frame.interaction, frame.feedback
    local title = frame.window and (frame.synthetic and "Test input only" or "Sign-in check")
        or (frame.synthetic and "Test session locked" or "Session locked")
    local labels = {
        demo="No password is needed for this preview.",
        start="Click Begin to enter.",
        ready=frame.synthetic and "Test input only." or "Type your password to unlock.",
        entered=frame.synthetic and "Test input entered." or "Input hidden. Press Enter.",
        checking="Checking...",
        failed=frame.synthetic and "Test input rejected." or "Could not unlock. Try again.",
        invalid="Input too long. Press Esc to clear.",
    }
    -- Keep compact outputs legible without splitting the layout or hit geometry.
    if w < 280 then
        title = frame.window and (frame.synthetic and "Test input" or "Sign-in check")
            or (frame.synthetic and "Test locked" or "Locked")
        labels = {
            demo="Preview only",
            start="Click Begin",
            ready=frame.synthetic and "Test only" or "Password",
            entered=frame.synthetic and "Test entered" or "Press Enter",
            checking="Checking...",
            failed=frame.synthetic and "Test rejected" or "Try again",
            invalid="Too long. Esc",
        }
    end
    local fill
    if feedback == "failed" or feedback == "invalid" then fill=0xffb79d
    elseif feedback == "start" then fill=state == "pressed" and 0x55c7bd or state == "hover" and 0xffe4ad or 0xffcf83
    elseif feedback == "checking" then fill=0xb1c1df
    elseif feedback == "entered" then fill=state == "pressed" and 0x55c7bd or 0x8ad8ff
    else fill=state == "pressed" and 0x55c7bd or state == "hover" and 0xc0fff0 or 0x92ecdc end
    local caption = feedback == "start" and "Begin" or feedback == "checking" and "Checking"
        or feedback == "demo" and "Unlock demo" or frame.window and "Check" or "Unlock"
    local card_w, card_h = math.min(400, w-24), 156
    local left, top = (w-card_w)//2, (h-card_h)//2
    local control = { height=44, radius=6, fill=fill, color=0x10131e, text=caption, overflow="ellipsis" }
    local submit
    if feedback == "checking" then submit=text.new(control)
    else control.action=lock.submit(); submit=button.new(control) end
    root.children={
        box.new({height=top}),
        layout.row({height=card_h, children={
            box.new({width=left}),
            layout.column({width=card_w, height=card_h, fill=0x202633, radius=10, padding=12, gap=8, children={
                text.new({height=28, color=0xf5f6f8, text=title, overflow="ellipsis"}),
                text.new({height=40, color=0xbad0e0, text=assert(labels[feedback]), overflow="ellipsis"}),
                submit,
            }}),
        }}),
    }
    return layout.column(root)
end }
