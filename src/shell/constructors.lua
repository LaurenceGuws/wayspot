function Shell(t) t.shell=true;return t end
function Panel(t) t.kind=3;return t end
function Banner(t) t.kind=4;return t end
function Row(t) t.kind=3;return t end
function Column(t) t.kind=4;return t end
function Label(t) t.kind=1;return t end
function Button(t) t.kind=2;return t end
function Picker(t) t.kind=4;return t end
function Clipboard(t) return t end
function Toolbar(t) t.kind=5;return t end
function Query(t) t.kind=6;return t end
function Results(t) t.kind=7;return t end
function Scrollbar(t) t.kind=8;return t end
function Clock(t) t.kind=1;t.bind='clock';return t end
function Repeat(t)
 if type(t)~='table' then error('repeat table required') end
 for k in pairs(t) do if k~='property' and k~='limit' and k~='item' then error('unknown repeat field') end end
 if type(t.property)~='string' or math.type(t.limit)~='integer' or t.limit<1 or t.limit>32 or type(t.item)~='function' then error('invalid repeat declaration') end
 local items={} local property,limit,item=t.property,t.limit,t.item for i=1,limit do local v=item(i) if type(v)~='table' then error('repeat item table required') end items[i]=v end
 return {repeat_children=true,property=property,items=items}
end
function WindowItem(t) t.kind=2;t.action='window_focus';t.text='Window';return t end
function WorkspaceItem(t) t.kind=2;t.action='workspace_focus';t.text='Workspace';return t end
function TrayItem(t) t.kind=2;t.action='tray_activate';t.text='Tray';return t end
local function record_children(t,kind)
 if type(t)~='table' then error('record collection table required') end
 for k in pairs(t) do if k~='limit' and k~='item' then error('unknown record collection field') end end
 if math.type(t.limit)~='integer' or t.limit<1 or t.limit>32 or type(t.item)~='function' then error('invalid record collection declaration') end
 local items={} local limit,item=t.limit,t.item for i=1,limit do local v=item(i) if type(v)~='table' then error('record item table required') end items[i]=v end
 return {record_children=kind,items=items}
end
function Windows(t) return record_children(t,'windows') end
function Workspaces(t) return record_children(t,'workspaces') end
function TrayItems(t) return record_children(t,'tray') end
