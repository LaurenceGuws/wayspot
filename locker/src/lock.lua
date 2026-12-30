-- Deterministic default presentation. The host supplies only coarse state.
local compiler = viewCompiler(function(node)
    if node.action ~= nil then
        assert(node.action.kind == "submit", "unknown lock presentation intent")
    end
    return node.action
end)
local layout = compiler.modules["wattle.layout"]
local box = compiler.modules["wattle.box"]
local text = compiler.modules["wattle.text"]
local button = compiler.modules["wattle.button"]

return function(frame)
    local w, h = frame.width, frame.height
    local root = { width=w, height=h, fill=0x10131e }
    -- A tiny or newly configured output can always receive an opaque cover.
    if w < 144 or h < 180 then
        return { nodes=compiler.compile(box.new(root), w, h, frame.node_limit) }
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
    local control = { height=44, fill=fill, color=0x10131e, text=caption }
    local submit
    if feedback == "checking" then submit=text.new(control)
    else control.action={kind="submit"}; submit=button.new(control) end
    root.children={
        box.new({height=top}),
        layout.row({height=card_h, children={
            box.new({width=left}),
            layout.column({width=card_w, height=card_h, fill=0x202633, radius=10, padding=12, gap=8, children={
                text.new({height=28, color=0xf5f6f8, text=title}),
                text.new({height=40, color=0xbad0e0, text=assert(labels[feedback]), overflow="ellipsis"}),
                submit,
            }}),
        }}),
    }
    return { nodes=compiler.compile(layout.column(root), w, h, frame.node_limit) }
end
