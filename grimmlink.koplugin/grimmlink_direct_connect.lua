-- Pair one trusted Adapter. Never export this grant via settings backups.
local M={}
local function address(s)
    s=tostring(s or ""):match("^%s*(.-)%s*$"):gsub("/+$","")
    if s=="" or s:find("[%s@?#\\]") then return end
    if not s:match("^https?://") then
        if s:find("/",1,true) then return end
        if not s:find(":",1,true) then s=s..":8085" end
        s="http://"..s
    end
    if not s:match("^https?://[%w%.%-_]+:?%d*$") and not s:match("^https?://%[[%x:]+%]:?%d*$") then return end
    local port=tonumber(s:match(":(%d+)$"))
    if s:sub(-1)==":" or (port and (port<1 or port>65535)) then return end
    return s
end
M.address=address

function M.install(G,d)
    local _,UI,Dialog=d._,d.UIManager,d.ButtonDialog
    function G:activePair()
        local pair=self.reader_grant
        if type(pair)=="table" and pair.url==self.server_url and pair.account==self.username
            and self.password=="" and type(pair.token)=="string" and pair.token:match("^glr_[%w_-]+$") then
            return pair
        end
    end

    function G:attachPair()
        local grant=self:activePair()
        local token=grant and grant.token
        local api=self.api
        if grant and api.server_url~=grant.url and api.server_url~=grant.remote then token=nil end
        if token~=api.device_token then
            api.session_context_revision=(api.session_context_revision or 0)+1
            api._last_auth_attempt=nil
            api.session_token,api.session_expires_at=nil,nil
        end
        api.device_token=token
        api.receipt_db=token and self.db or nil
        local previous=api.reader_route
        api.reader_route=nil
        if token and type(grant.id)=="string" and #grant.id==32 and grant.id:match("^%x+$") then
            local lan=self.connection_mode~="remote" and grant.url or nil
            local remote=self.connection_mode~="local" and grant.remote==self.remote_url
                and grant.remote~="" and grant.remote or nil
            api.reader_route={id=grant.id,lan=lan,remote=remote,
                key=table.concat({grant.id,lan or "",remote or ""},"|")}
            api.fallback_url=nil
        end
        if not previous or not api.reader_route or previous.key~=api.reader_route.key then
            api.route_result,api.route_retry=nil,nil
        end
        if token then
            api.session_token=token
            api.session_expires_at=nil
            if api.fallback_url~=grant.remote then api.fallback_url=nil end
        end
    end

    local function connected(p)
        p:markFirstRunSetupCompleted()
        p:refreshApiClient(true)
        p:clearTabItemsCache()
        p:showChoiceAction(_("Adapter connected. Choose the shelves to sync?"),_("My Shelves"),_("Done"),
            function() p:showMyShelves() end)
    end

    function G:pairReader(url,code)
        url=address(url)
        code=tostring(code or ""):gsub("%s+","")
        if not url or not code:match("^%d%d%d%d%d%d$") then
            self:showMessage(_("Enter the Adapter address and a six-digit code."),4) return
        end
        if self._pair_running or not self:requireReady({require_api=true}) then return end
        if not self:isOnline() then self:showMessage(_("Offline"),3) return end
        local name=self.device_name or self:defaultDeviceName()
        self._pair_running=true
        self:runAdapterRequest(function(api)
            local r=api:_performRequest(url,"POST",api:_apiPath("/device/pair"),{code=code,name=name},nil,8,true)
            return r.success,r.response,r.code
        end,function(ok,result,http)
            self._pair_running=nil
            if not ok or type(result)~="table" or type(result.deviceToken)~="string"
                or not result.deviceToken:match("^glr_[%w_-]+$") or not tonumber(result.userId) then
                self:showMessage(http==401 and _("Code expired or incorrect. Generate a new code in Devices.")
                    or _("Pairing failed. Check the Adapter address and network."),5)
                return
            end
            local account="reader-"..result.userId
            local profile={url=url,account=account,token=result.deviceToken,id=result.deviceId}
            if not self:saveSetting("reader_grant",profile) then
                self:showMessage(_("Could not save device access. Revoke this device in the Adapter."),5) return
            end
            self:saveSetting("connection_mode","auto")
            self:saveConnectionSettings(url,account,"","",{prompt_test=false})
            local suggested=result.addresses or {}
            local alternate=address(suggested.remote)
            local lan=address(suggested["local"])
            if alternate==url then alternate=lan end
            if alternate and alternate~=url then
                self:showChoiceAction(_("Trust both Adapter addresses?").."\n"..url.."\n"..alternate,
                    _("Use both"),_("Only this address"),function()
                        if self:activePair()~=profile then return end
                        if alternate==lan then profile.url,alternate=lan,url end
                        profile.remote=alternate
                        self:saveSetting("reader_grant",profile)
                        self:saveConnectionSettings(profile.url,account,"",alternate,{prompt_test=false})
                        connected(self)
                    end,function() connected(self) end)
            else connected(self) end
        end,nil,true,true,"pair")
    end

    function G:showPairDevice()
        self:showTextInput(_("Adapter address"),self.server_url or "","192.168.1.50:8085",false,function(value)
            local url=address(value)
            if not url then self:showMessage(_("Invalid Adapter address"),3) return end
            self:showTextInput(_("Pairing code from Adapter → Devices"),"","000000",true,
                function(code) self:pairReader(url,code) end)
        end)
    end

    function G:showSimpleConnect()
        self:showTextInput(_("Adapter address"),self.server_url or "","192.168.1.50:8085",false,function(value)
            local url=address(value)
            if not url then self:showMessage(_("Invalid Adapter address"),3) return end
            self:showTextInput(_("KOSync username"),self:activePair() and "" or self.username,"",false,function(user)
                self:showTextInput(_("KOSync password"),"","",true,function(password)
                    if user=="" or password=="" then self:showMessage(_("Account required"),3) return end
                    self:runAdapterRequest(function(api)
                        local probe=setmetatable({username=user,password=password,reader_route=false,
                            session_token=false,device_token=false},{__index=api})
                        local r=probe:_performRequest(url,"POST",probe:_apiPath("/auth/session"),nil,nil,15)
                        return r.success,r.response,r.code
                    end,function(ok,result)
                        if not ok or type(result)~="table" or not result.accessToken then
                            self:showMessage(_("Could not sign in. Existing settings kept."),4) return
                        end
                        self:saveSetting("reader_grant",false)
                        self:saveSetting("connection_mode","auto")
                        self:saveConnectionSettings(url,user,password,"",{prompt_test=false})
                        connected(self)
                        self.api.session_token=result.accessToken
                    end,nil,true,true,"setup")
                end)
            end)
        end)
    end

    function G:showConnectChoices()
        self:showChoiceAction(_("Connect to GrimmLink"),_("Pair Device"),_("KOSync Login"),
            function() self:showPairDevice() end,function() self:showSimpleConnect() end)
    end

    function G:selectConnectionMode()
        local box
        local rows={}
        for i,mode in ipairs({"auto","local","remote"}) do
            local text=({_("Auto"),_("Local Only"),_("Remote Only")})[i]
            rows[i]={{text=text,callback=function()
                UI:close(box)
                if mode=="remote" and (not self.remote_url or self.remote_url=="") then
                    self:showMessage(_("Set a Remote URL first."),3) return
                end
                self:saveSetting("connection_mode",mode)
                self:refreshApiClient(true)
            end}}
        end
        box=Dialog:new{title=_("Connection Mode"),buttons=rows}
        UI:show(box)
    end

    function G:configurePairedRemote()
        local grant=self:activePair()
        if not grant then self:configureRemoteUrl() return end
        self:showTextInput(_("Trusted alternate address of this Adapter"),self.remote_url or "","100.x.x.x:8085",false,function(value)
            local url=value=="" and "" or address(value)
            if not url then self:showMessage(_("Invalid Adapter address"),3) return end
            self:showChoiceAction(_("Allow this address to receive your device token?").."\n"..url,
                _("Save"),_("Cancel"),function()
                    if self:activePair()~=grant then return end
                    grant.remote=url
                    self:saveSetting("reader_grant",grant)
                    if url=="" then self:saveSetting("connection_mode","auto") end
                    self:saveSetting("remote_url",url)
                end)
        end)
    end

    function G:disconnectReader()
        if not self:activePair() then return end
        self:showChoiceAction(_("Revoke this device and cancel its pending Adapter uploads?"),_("Revoke"),_("Cancel"),function()
            self:refreshApiClient(true)
            self:runAdapterRequest(function(api)
                local ok,code=api:request("DELETE",api:_apiPath("/device/pair"),nil,nil,6)
                return ok or code==401,nil,code
            end,function(ok)
                if not ok then self:showMessage(_("Unable to revoke. Use Adapter → Devices."),4) return end
                self:saveSetting("reader_grant",false)
                self:saveSetting("username","")
                self:saveSetting("first_run_setup_completed",false)
                self._direct_status=nil
                self:showMessage(_("Device disconnected."),3)
            end,nil,false,true,"revoke")
        end)
    end
end
return M
