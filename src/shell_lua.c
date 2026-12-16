#include <lua.h>
#include <lauxlib.h>
#include <lualib.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>
#include <stdio.h>

#ifndef WAYS_EXPECTED_LUA_RELEASE
#define WAYS_EXPECTED_LUA_RELEASE 50501
#endif
#if LUA_VERSION_RELEASE_NUM != WAYS_EXPECTED_LUA_RELEASE
#error "Lua headers do not match selected release"
#endif
enum { MAX_NODES=32, MAX_TEMPLATES=8, MAX_DEPTH=6, MAX_TEXT=96, MAX_SOURCE=65536, HEAP_CAP=1024*1024 };
enum { LABEL=1, BUTTON=2, ROW=3, COLUMN=4, TOOLBAR=5, QUERY=6, RESULTS=7, SCROLLBAR=8 };
enum { STATIC=0, CLOCK=1, PICKER_RECEIPT=2, NOTIFICATION_SUMMARY=3, NOTIFICATION_BODY=4 };
enum { NO_ACTION=0, LUA_ACTION=1, PICKER=2 };
typedef struct {
    uint32_t kind,key,parent,width,height,padding,padding_y,gap,color,foreground,inset_x,inset_y,wrap,len,binding,action;
    int32_t handler;
    char text[MAX_TEXT];
} Node;
typedef struct { uint32_t count; Node nodes[MAX_NODES]; } Config;
typedef struct { uint32_t selector_len; char selector[MAX_TEXT]; Config config; } Template;
typedef struct { uint32_t count; Template templates[MAX_TEMPLATES]; uint32_t has_picker, has_notification; Template picker, notification; } ShellConfig;
typedef struct { uint32_t color,len; char text[MAX_TEXT]; } Action;
typedef struct { lua_State *L; size_t live,peak; const char *source; size_t length; ShellConfig *out; } Owner;

static void *track(void *ud,void *ptr,size_t old,size_t next) {
    Owner *o=ud;
    if (!ptr) old=0;
    if (old>o->live) abort();
    if (!next) {free(ptr);o->live-=old;return NULL;}
    if (next>HEAP_CAP-(o->live-old)) return NULL;
    void *p=realloc(ptr,next); if(!p)return NULL;
    o->live=o->live-old+next;
    if(o->live>o->peak)o->peak=o->live;
    return p;
}
static void limit(lua_State *L,lua_Debug *ar) {(void)ar;luaL_error(L,"instruction budget exhausted");}
static void rawfield(lua_State *L,const char *key) {lua_pushstring(L,key);lua_rawget(L,-2);}
static uint32_t integer(lua_State *L,const char *key,uint32_t min,uint32_t max) {
    rawfield(L,key);
    if(!lua_isinteger(L,-1))luaL_error(L,"integer required: %s",key);
    lua_Integer n=lua_tointeger(L,-1);
    if(n<min||n>max)luaL_error(L,"out of range: %s",key);
    lua_pop(L,1);return (uint32_t)n;
}
static uint32_t optional_integer(lua_State *L,const char *key,uint32_t fallback,uint32_t max) {
    rawfield(L,key);
    if(lua_isnil(L,-1)){lua_pop(L,1);return fallback;}
    if(!lua_isinteger(L,-1))luaL_error(L,"integer required: %s",key);
    lua_Integer n=lua_tointeger(L,-1);
    if(n<0||n>max)luaL_error(L,"out of range: %s",key);
    lua_pop(L,1);return (uint32_t)n;
}
static uint32_t text(lua_State *L,char *out) {
    rawfield(L,"text");size_t n=0;
    if(lua_type(L,-1)!=LUA_TSTRING)luaL_error(L,"text required");
    const char *s=lua_tolstring(L,-1,&n);
    if(!n||n>=MAX_TEXT||memchr(s,0,n))luaL_error(L,"text outside bounds");
    memcpy(out,s,n);lua_pop(L,1);return (uint32_t)n;
}
static const char constructors[]=
    "function Shell(t) t.shell=true;return t end\n"
    "function Panel(t) t.kind=3;return t end\n"
    "function Banner(t) t.kind=4;return t end\n"
    "function Row(t) t.kind=3;return t end\n"
    "function Column(t) t.kind=4;return t end\n"
    "function Label(t) t.kind=1;return t end\n"
    "function Button(t) t.kind=2;return t end\n"
    "function Picker(t) t.kind=4;return t end\n"
    "function Toolbar(t) t.kind=5;return t end\n"
    "function Query(t) t.kind=6;return t end\n"
    "function Results(t) t.kind=7;return t end\n"
    "function Scrollbar(t) t.kind=8;return t end\n"
    "function Clock(t) t.kind=1;t.bind='clock';return t end\n";

static int key_equal(lua_State *L,int index,const char *expected) {
    size_t len=0;
    const char *key=lua_type(L,index)==LUA_TSTRING?lua_tolstring(L,index,&len):NULL;
    return key&&len==strlen(expected)&&!memcmp(key,expected,len);
}
static void fields(lua_State *L,const char *const *allowed) {
    lua_pushnil(L);
    while(lua_next(L,-2)){
        size_t i=0;
        while(allowed[i]&&!key_equal(L,-2,allowed[i]))i++;
        if(!allowed[i])luaL_error(L,"unknown component field");
        lua_pop(L,1);
    }
}
static void node_fields(lua_State *L,uint32_t kind,unsigned depth) {
    static const char *const common[]={"kind","id","width","height","color",NULL};
    static const char *const root[]={"kind","id","width","height","color","output","padding","padding_y","gap","children",NULL};
    static const char *const container[]={"kind","id","width","height","color","padding","padding_y","gap","children",NULL};
    static const char *const label[]={"kind","id","width","height","color","foreground","inset_x","inset_y","wrap","bind","text",NULL};
    static const char *const button[]={"kind","id","width","height","color","foreground","inset_x","inset_y","text","action","on_click",NULL};
    static const char *const scrollbar[]={"kind","id","width","height","color","foreground",NULL};
    fields(L,(kind==ROW||kind==COLUMN)?(depth==0?root:container):kind==LABEL?label:kind==BUTTON?button:kind==SCROLLBAR?scrollbar:common);
}

static size_t dense_array(lua_State *L,size_t max) {
    if(!lua_istable(L,-1))luaL_error(L,"array required");
    size_t count=lua_rawlen(L,-1),seen=0;
    if(count>max)luaL_error(L,"array bounds exceeded");
    lua_pushnil(L);
    while(lua_next(L,-2)){
        if(!lua_isinteger(L,-2))luaL_error(L,"array key required");
        lua_Integer key=lua_tointeger(L,-2);
        if(key<1||(lua_Unsigned)key>count)luaL_error(L,"sparse array");
        seen++;lua_pop(L,1);
    }
    if(seen!=count)luaL_error(L,"sparse array");
    return count;
}

static void parse_node(lua_State *L,Config *c,uint32_t parent,unsigned depth) {
    if(depth>MAX_DEPTH||c->count>=MAX_NODES)luaL_error(L,"tree bounds exceeded");
    if(!lua_istable(L,-1))luaL_error(L,"component table required");
    uint32_t index=c->count++;
    Node *n=&c->nodes[index];
    n->parent=parent;
    n->kind=integer(L,"kind",LABEL,SCROLLBAR);
    node_fields(L,n->kind,depth);
    n->key=integer(L,"id",1,UINT32_MAX);
    for(uint32_t i=0;i<index;i++)if(c->nodes[i].key==n->key)luaL_error(L,"duplicate component id");
    n->width=integer(L,"width",n->kind==SCROLLBAR?4:24,1280);n->height=integer(L,"height",20,520);
    n->color=integer(L,"color",0,0xffffff);
    n->handler=LUA_NOREF;
    if(n->kind==ROW||n->kind==COLUMN) {
        n->padding=integer(L,"padding",0,24);n->padding_y=optional_integer(L,"padding_y",n->padding,24);n->gap=integer(L,"gap",0,24);
        rawfield(L,"children");
        if(!lua_istable(L,-1))luaL_error(L,"children table required");
        size_t count=dense_array(L,MAX_NODES);
        if(!count)luaL_error(L,"child count outside bounds");
        for(size_t i=0;i<count;i++){
            lua_rawgeti(L,-1,(lua_Integer)i+1);
            parse_node(L,c,index,depth+1);lua_pop(L,1);
        }
        lua_pop(L,1);
        return;
    }
    n->foreground=optional_integer(L,"foreground",0xf4f4f4,0xffffff);
    if(n->kind>=TOOLBAR)return;
    n->inset_x=optional_integer(L,"inset_x",6,24);
    n->inset_y=optional_integer(L,"inset_y",1,24);
    n->wrap=optional_integer(L,"wrap",0,1);
    rawfield(L,"bind");
    if(lua_isnil(L,-1))n->binding=STATIC;
    else if(n->kind!=LABEL||lua_type(L,-1)!=LUA_TSTRING)luaL_error(L,"invalid binding");
    else {
        size_t len;const char *s=lua_tolstring(L,-1,&len);
        if(len==5&&!memcmp(s,"clock",5))n->binding=CLOCK;
        else if(len==14&&!memcmp(s,"picker_receipt",14))n->binding=PICKER_RECEIPT;
        else if(len==20&&!memcmp(s,"notification_summary",20))n->binding=NOTIFICATION_SUMMARY;
        else if(len==17&&!memcmp(s,"notification_body",17))n->binding=NOTIFICATION_BODY;
        else luaL_error(L,"unknown binding");
    }
    lua_pop(L,1);
    if(n->binding==STATIC)n->len=text(L,n->text);
    if(n->kind==BUTTON) {
        rawfield(L,"action");
        if(lua_isnil(L,-1)) {
            lua_pop(L,1);rawfield(L,"on_click");
            if(!lua_isfunction(L,-1))luaL_error(L,"button handler required");
            n->action=LUA_ACTION;n->handler=luaL_ref(L,LUA_REGISTRYINDEX);
        } else {
            size_t len;const char *s=lua_type(L,-1)==LUA_TSTRING?lua_tolstring(L,-1,&len):NULL;
            if(!s||len!=6||memcmp(s,"picker",6))luaL_error(L,"unknown capability");
            lua_pop(L,1);rawfield(L,"on_click");
            if(!lua_isnil(L,-1))luaL_error(L,"ambiguous button action");
            lua_pop(L,1);n->action=PICKER;
        }
    }
}
static void parse_template(lua_State *L,Template *t) {
    if(!lua_istable(L,-1))luaL_error(L,"template table required");
    rawfield(L,"output");
    if(lua_isnil(L,-1)){
        t->selector[0]='*';t->selector_len=1;
    }else{
        size_t len=0;const char *name=lua_type(L,-1)==LUA_TSTRING?lua_tolstring(L,-1,&len):NULL;
        if(!name||!len||len>=MAX_TEXT||memchr(name,0,len))luaL_error(L,"invalid output selector");
        memcpy(t->selector,name,len);t->selector_len=(uint32_t)len;
    }
    lua_pop(L,1);
    Config *c=&t->config;
    parse_node(L,c,UINT32_MAX,0);
    if((c->nodes[0].kind!=ROW&&c->nodes[0].kind!=COLUMN)||c->nodes[0].width<200||c->nodes[0].height<32)
        luaL_error(L,"root panel geometry invalid");
}
static void parse_panel(lua_State *L,ShellConfig *shell) {
    if(shell->count>=MAX_TEMPLATES)luaL_error(L,"panel bounds exceeded");
    uint32_t index=shell->count++;
    Template *t=&shell->templates[index];
    parse_template(L,t);
    for(uint32_t i=0;i<index;i++) {
        Template *other=&shell->templates[i];
        if(other->selector_len==t->selector_len&&!memcmp(other->selector,t->selector,t->selector_len))luaL_error(L,"duplicate output selector");
    }
}
static int install(lua_State *L) {
    Owner *o=lua_touserdata(L,1);ShellConfig *shell=o->out;
    luaL_checkversion(L);
    luaL_requiref(L,"_G",luaopen_base,1);lua_pop(L,1);
    luaL_requiref(L,"string",luaopen_string,1);lua_pop(L,1);
    luaL_requiref(L,"table",luaopen_table,1);lua_pop(L,1);
    luaL_requiref(L,"math",luaopen_math,1);lua_pop(L,1);
    const char *remove[]={"dofile","loadfile","load","print","collectgarbage","pcall","xpcall","setmetatable","getmetatable","warn",NULL};
    for(size_t i=0;remove[i];i++){lua_pushnil(L);lua_setglobal(L,remove[i]);}
    if(luaL_loadbufferx(L,constructors,sizeof constructors-1,"constructors","t")!=LUA_OK)return lua_error(L);
    lua_call(L,0,0);
    if(luaL_loadbufferx(L,o->source,o->length,"shell","t")!=LUA_OK)return lua_error(L);
    lua_call(L,0,1);
    if(!lua_istable(L,-1))return luaL_error(L,"shell table required");
    rawfield(L,"shell");
    if(lua_type(L,-1)!=LUA_TBOOLEAN||!lua_toboolean(L,-1))return luaL_error(L,"Shell root required");
    lua_pop(L,1);
    static const char *const shell_fields[]={"shell","panels","picker","notification",NULL};
    fields(L,shell_fields);
    rawfield(L,"panels");
    if(!lua_isnil(L,-1)){
        if(!lua_istable(L,-1))return luaL_error(L,"panels table required");
        size_t count=dense_array(L,MAX_TEMPLATES);
        for(size_t i=0;i<count;i++){
            lua_rawgeti(L,-1,(lua_Integer)i+1);parse_panel(L,shell);lua_pop(L,1);
        }
    }
    lua_pop(L,1);
    rawfield(L,"picker");
    if(!lua_isnil(L,-1)){parse_template(L,&shell->picker);shell->has_picker=1;}
    lua_pop(L,1);
    rawfield(L,"notification");
    if(!lua_isnil(L,-1)){parse_template(L,&shell->notification);shell->has_notification=1;}
    lua_pop(L,1);
    return 0;
}
static void report(lua_State *L) {
    const char *s=lua_type(L,-1)==LUA_TSTRING?lua_tostring(L,-1):NULL;
    fprintf(stderr,"LUA_REFUSAL %.160s\n",s?s:"non-text error");
}
void shell_close(Owner *o) {
    if(o->L)lua_close(o->L);
    if(o->live)abort();
    free(o);
}
Owner *shell_load(const char *source,size_t length,ShellConfig *out) {
    if(!length||length>MAX_SOURCE)return NULL;
    Owner *o=calloc(1,sizeof *o);if(!o)return NULL;
    o->source=source;o->length=length;o->out=out;
    memset(out,0,sizeof *out);
    o->L=lua_newstate(track,o,0x582904u);
    if(!o->L){shell_close(o);return NULL;}
    lua_pushcfunction(o->L,install);lua_pushlightuserdata(o->L,o);
    lua_sethook(o->L,limit,LUA_MASKCOUNT,100000);
    int rc=lua_pcall(o->L,1,0,0);lua_sethook(o->L,NULL,0,0);
    if(rc!=LUA_OK){report(o->L);shell_close(o);return NULL;}
    o->source=NULL;o->out=NULL;o->length=0;
    return o;
}
typedef struct {int32_t handler;uint32_t count;Action *out;} Request;
static int action_call(lua_State *L) {
    Request *r=lua_touserdata(L,1);
    lua_rawgeti(L,LUA_REGISTRYINDEX,r->handler);
    if(!lua_isfunction(L,-1))return luaL_error(L,"missing action");
    lua_pushinteger(L,r->count);lua_call(L,1,1);
    if(!lua_istable(L,-1))return luaL_error(L,"action must return table");
    static const char *const result_fields[]={"color","text",NULL};
    fields(L,result_fields);
    r->out->color=integer(L,"color",0,0xffffff);r->out->len=text(L,r->out->text);
    return 0;
}
int shell_action(Owner *o,int32_t handler,uint32_t count,Action *out) {
    memset(out,0,sizeof *out);Request r={handler,count,out};
    lua_State *L=o->L;
    lua_pushcfunction(L,action_call);lua_pushlightuserdata(L,&r);
    lua_sethook(L,limit,LUA_MASKCOUNT,10000);
    int rc=lua_pcall(L,1,0,0);lua_sethook(L,NULL,0,0);
    if(rc!=LUA_OK){report(L);lua_pop(L,1);return 0;}
    return 1;
}
size_t shell_bytes(Owner *o){return o->live;}
