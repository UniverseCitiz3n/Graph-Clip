#requires -Version 7.0
BeforeAll {
    Import-Module (Join-Path $PSScriptRoot 'GraphClip.psm1') -Force

    function New-FakeJwt {
        param([int]$ExpOffsetSec = 3600, [hashtable]$ExtraClaims = @{})
        $encode = { param($o) [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes(($o | ConvertTo-Json -Compress))).TrimEnd('=').Replace('+', '-').Replace('/', '_') }
        $exp = [DateTimeOffset]::UtcNow.AddSeconds($ExpOffsetSec).ToUnixTimeSeconds()
        $claims = @{ aud = 'https://graph.microsoft.com'; upn = 'test@contoso.com'; exp = $exp }
        foreach ($key in $ExtraClaims.Keys) { $claims[$key] = $ExtraClaims[$key] }
        "$(& $encode @{ alg = 'none' }).$(& $encode $claims).fake_sig-1"
    }

    # Quotes a value like Edge DevTools does for PowerShell: double-quoted, backtick escapes, CR/LF as `r`n.
    function ConvertTo-DevToolsLiteral {
        param([string]$Value)
        $escaped = $Value.Replace('`', '``').Replace('$', '`$').Replace('"', '`"').Replace("`r", '`r').Replace("`n", '`n')
        '"' + $escaped + '"'
    }

    # Mirrors what Edge DevTools emits ("Copy as PowerShell").
    function New-DevToolsText {
        param(
            [string]$Token = "Bearer $(New-FakeJwt)",
            [string]$Uri = 'https://graph.microsoft.com/beta/deviceManagement/managedDevices(''bffbbc00-d09f-485a-95a8-2eb222b56830'')/deviceInventories(''ApplicationProperties'')?`$expand=instances(`$expand=Microsoft.Graph.deviceInventorySimpleItem/properties)',
            [string]$Method,
            [string]$Body,
            [switch]$BodyAsBytes,
            [hashtable]$ExtraHeaders = @{}
        )
        $methodArg = if ($Method) { " -Method `"$Method`"" } else { '' }
        $bodyArg = ''
        if ($Body) {
            $literal = ConvertTo-DevToolsLiteral -Value $Body
            $bodyValue = if ($BodyAsBytes) { "([System.Text.Encoding]::UTF8.GetBytes($literal))" } else { $literal }
            $bodyArg = " ``" + [Environment]::NewLine + "-Body $bodyValue"
        }
        $authHeader = if ($Token) { "  `"authorization`"=`"$Token`"" } else { '' }
        $extra = ($ExtraHeaders.GetEnumerator() | ForEach-Object { "  $(ConvertTo-DevToolsLiteral $_.Key)=$(ConvertTo-DevToolsLiteral $_.Value)" }) -join [Environment]::NewLine
        @"
`$session = New-Object Microsoft.PowerShell.Commands.WebRequestSession
`$session.UserAgent = "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36"
Invoke-WebRequest -UseBasicParsing -Uri "$Uri"$methodArg ``
-WebSession `$session ``
-Headers @{
"authority"="graph.microsoft.com"
  "method"="GET"
  "path"="/beta/x"
  "scheme"="https"
  "accept"="*/*"
$authHeader
  "origin"="https://intune.microsoft.com"
  "sec-ch-ua"="``"Not-A.Brand``";v=``"99``", ``"Microsoft Edge``";v=``"157``""
  "sec-ms-gec"="ABC"
$extra
} ``
-ContentType "application/json"$bodyArg
"@
    }
}

Describe 'ConvertFrom-DevToolsRequest' {
    It 'extracts uri, method, headers and ignores session lines' {
        $request = @(ConvertFrom-DevToolsRequest -Text (New-DevToolsText))
        $request.Count | Should -Be 1
        $request[0].Method | Should -Be 'Get'
        $request[0].Uri | Should -BeLike "https://graph.microsoft.com/beta/deviceManagement/managedDevices('*')/deviceInventories('ApplicationProperties')?`$expand=instances(`$expand=*)"
        $request[0].Headers.Contains('Authorization') | Should -BeTrue
    }

    It 'reads the method from -Method and falls back to the method header' {
        (ConvertFrom-DevToolsRequest -Text (New-DevToolsText -Method 'PATCH' -Body '{}')).Method | Should -Be 'Patch'
        (ConvertFrom-DevToolsRequest -Text (New-DevToolsText)).Method | Should -Be 'Get'
    }

    It 'unwraps [System.Text.Encoding]::UTF8.GetBytes bodies' {
        $body = '{"name":"zażółć","price":"$5"}'
        $request = ConvertFrom-DevToolsRequest -Text (New-DevToolsText -Method 'POST' -Body $body -BodyAsBytes)
        $request.Body | Should -BeExactly $body
    }

    It 'returns one object per request' {
        $text = (New-DevToolsText) + [Environment]::NewLine + (New-DevToolsText -Method 'DELETE')
        @(ConvertFrom-DevToolsRequest -Text $text).Count | Should -Be 2
    }

    It 'never executes code embedded in the text' {
        $marker = Join-Path $TestDrive 'pwned.txt'
        $evil = (New-DevToolsText -Uri 'https://graph.microsoft.com/v1.0/me') + "`nNew-Item -Path '$marker' -ItemType File"
        $null = ConvertFrom-DevToolsRequest -Text $evil
        $null = Convert-DevToolsRequest -Text $evil
        $marker | Should -Not -Exist
    }

    It 'skips requests whose values need evaluation' {
        $text = 'Invoke-WebRequest -Uri "https://graph.microsoft.com/v1.0/$(New-Item -Path C:\nope -ItemType File)" -Headers @{ "authorization"="Bearer abc" }'
        @(ConvertFrom-DevToolsRequest -Text $text).Count | Should -Be 0
    }

    It 'returns nothing for text that does not parse' {
        @(ConvertFrom-DevToolsRequest -Text 'Invoke-WebRequest -Uri "unterminated').Count | Should -Be 0
    }
}

Describe 'Convert-DevToolsRequest' {
    It 'produces a snippet without token or noisy headers' {
        $jwt = New-FakeJwt
        $result = Convert-DevToolsRequest -Text (New-DevToolsText -Token "Bearer $jwt")
        $result.Status | Should -Be 'Converted'
        $result.Token | Should -Be "Bearer $jwt"
        $result.Snippet | Should -Match '^Invoke-RestMethod -Method Get -Uri "https://graph\.microsoft\.com/beta/'
        $result.Snippet | Should -Match "Authorization = \[Environment\]::GetEnvironmentVariable\('MSGRAPH_TOKEN', 'Machine'\)"
        $result.Snippet | Should -Not -Match 'WebSession|sec-ch|origin|accept|authority|\$session|Invoke-WebRequest'
        $result.Snippet.Contains($jwt) | Should -BeFalse
        $result.Snippet | Should -Not -Match '-ContentType'
    }

    It 'references the user variable or embeds the token according to the storage mode' {
        $jwt = New-FakeJwt
        $text = New-DevToolsText -Token "Bearer $jwt"
        $user = (Convert-DevToolsRequest -Text $text -TokenStorage User).Snippet
        $user | Should -Match "Authorization = \[Environment\]::GetEnvironmentVariable\('MSGRAPH_TOKEN', 'User'\)"
        $user.Contains($jwt) | Should -BeFalse
        $inline = (Convert-DevToolsRequest -Text $text -TokenStorage Inline).Snippet
        $inline | Should -Match ([regex]::Escape("Authorization = 'Bearer $jwt'"))
        $inline | Should -Not -Match 'GetEnvironmentVariable'
    }

    It 'keeps only the functional header allowlist' {
        $extra = @{ ConsistencyLevel = 'eventual'; prefer = 'odata.maxpagesize=999'; 'if-match' = 'W/"abc"' }
        $snippet = (Convert-DevToolsRequest -Text (New-DevToolsText -ExtraHeaders $extra)).Snippet
        $snippet | Should -Match "ConsistencyLevel = 'eventual'"
        $snippet | Should -Match "Prefer = 'odata\.maxpagesize=999'"
        $snippet | Should -Match "If-Match = 'W/`"abc`"'"
    }

    It 'matches the authorization header regardless of case' {
        $text = New-DevToolsText -Token $null -ExtraHeaders @{ Authorization = "Bearer $(New-FakeJwt)" }
        (Convert-DevToolsRequest -Text $text).Status | Should -Be 'Converted'
    }

    It 'accepts opaque (non-JWT) bearer tokens' {
        $result = Convert-DevToolsRequest -Text (New-DevToolsText -Token 'Bearer jTx18J06C0YJkFWFSLA4_suM2EGgVQKjvaq4_LKG9')
        $result.Status | Should -Be 'Converted'
        $result.TokenInfo | Should -BeNullOrEmpty
    }

    It 'keeps content type and body for POST' {
        $result = Convert-DevToolsRequest -Text (New-DevToolsText -Method 'POST' -Body '{"displayName":"x"}')
        $result.Snippet | Should -Match '-Method Post '
        $result.Snippet | Should -Match '-ContentType "application/json"'
        $result.Snippet | Should -Match ([regex]::Escape('-Body ''{"displayName":"x"}'''))
    }

    It 'uses a here-string for multi-line bodies' {
        $result = Convert-DevToolsRequest -Text (New-DevToolsText -Method 'POST' -Body "{`n  `"a`": 1`n}")
        $result.Snippet | Should -Match "(?s)^\`$body = @'.*'@.*-Body \`$body$"
    }

    It 'falls back from Invoke-RecurenceRestMethod when a body is present' {
        $get = Convert-DevToolsRequest -Text (New-DevToolsText) -Cmdlet Invoke-RecurenceRestMethod
        $get.Snippet | Should -Match '^Invoke-RecurenceRestMethod '
        $post = Convert-DevToolsRequest -Text (New-DevToolsText -Method 'POST' -Body '{}') -Cmdlet Invoke-RecurenceRestMethod
        $post.Snippet | Should -Match '^Invoke-RestMethod '
    }

    It 'rejects requests that are not for Microsoft Graph' {
        $text = New-DevToolsText -Uri 'https://api.manage.microsoft.com/x' -Token "Bearer $(New-FakeJwt)"
        (Convert-DevToolsRequest -Text $text).Status | Should -Be 'NoGraphRequest'
    }

    It 'rejects lookalike hosts' {
        $text = New-DevToolsText -Uri 'https://graph.microsoft.com.evil.example/v1.0/me'
        (Convert-DevToolsRequest -Text $text).Status | Should -Be 'NoGraphRequest'
    }

    It 'reports a missing authorization header' {
        (Convert-DevToolsRequest -Text (New-DevToolsText -Token $null)).Status | Should -Be 'NoAuthorization'
    }

    It 'rejects malformed tokens' {
        (Convert-DevToolsRequest -Text (New-DevToolsText -Token 'Basic abc')).Status | Should -Be 'InvalidToken'
        (Convert-DevToolsRequest -Text (New-DevToolsText -Token 'Bearer a b;calc')).Status | Should -Be 'InvalidToken'
    }

    It 'rejects expired tokens' {
        $result = Convert-DevToolsRequest -Text (New-DevToolsText -Token "Bearer $(New-FakeJwt -ExpOffsetSec -600)")
        $result.Status | Should -Be 'Expired'
        $result.Snippet | Should -BeNullOrEmpty
    }

    It 'rejects tokens with malformed expiration claims' {
        $token = New-FakeJwt -ExtraClaims @{ exp = 'invalid' }
        $result = Convert-DevToolsRequest -Text (New-DevToolsText -Token "Bearer $token")
        $result.Status | Should -Be 'InvalidToken'
        $result.Snippet | Should -BeNullOrEmpty
    }

    It 'ignores arbitrary clipboard text' {
        (Convert-DevToolsRequest -Text 'just some text').Status | Should -Be 'NotDevTools'
        (Convert-DevToolsRequest -Text '').Status | Should -Be 'NotDevTools'
    }
}

Describe 'Format-GraphSnippet round trip' {
    BeforeEach {
        Mock Invoke-RestMethod { }
    }

    It 'reproduces uri and body exactly after execution' -ForEach @(
        @{ Name = 'dollar and quotes'; Uri = 'https://graph.microsoft.com/v1.0/users?$filter=startswith(displayName,''a'')&$top=5'; Body = '{"a":"it''s $x `y"}' }
        @{ Name = 'smart quotes'; Uri = ('https://graph.microsoft.com/v1.0/me?x=' + [char]0x201C + 'q' + [char]0x201D); Body = ('{"a":"' + [char]0x2018 + 'b' + [char]0x2019 + ' ' + [char]0x201C + 'c' + [char]0x201D + '"}') }
        @{ Name = 'multi-line'; Uri = 'https://graph.microsoft.com/v1.0/me'; Body = "{`r`n  `"a`": `"b`"`r`n}" }
        @{ Name = 'here-string terminator inside'; Uri = 'https://graph.microsoft.com/v1.0/me'; Body = "line1`n'@ tricky`nline3" }
    ) {
        $request = [pscustomobject]@{
            Method      = 'Post'
            Uri         = $Uri
            Headers     = [ordered]@{ authorization = 'Bearer x' }
            Body        = $Body
            ContentType = 'application/json'
        }
        $snippet = Format-GraphSnippet -Request $request
        Invoke-Expression $snippet
        $expectedBody = $Body -replace "`r`n|`r|`n", [Environment]::NewLine
        if ($Body -match "'@") {
            $expectedBody = $Body
        }
        Should -Invoke Invoke-RestMethod -Times 1 -Exactly -ParameterFilter {
            $Uri -ceq $request.Uri -and $Method -eq 'Post' -and $ContentType -eq 'application/json' -and
            ($Body -replace "`r`n|`r|`n", "`n") -ceq ($expectedBody -replace "`r`n|`r|`n", "`n")
        }
    }
}

Describe 'Test-DevToolsRequestText' {
    It 'matches DevTools output for Graph' {
        Test-DevToolsRequestText -Text (New-DevToolsText) | Should -BeTrue
    }
    It 'matches a bare Invoke-WebRequest for Graph' {
        Test-DevToolsRequestText -Text 'Invoke-WebRequest -Uri "https://graph.microsoft.com/v1.0/me"' | Should -BeTrue
    }
    It 'ignores everything else, including its own output' {
        Test-DevToolsRequestText -Text 'hello' | Should -BeFalse
        Test-DevToolsRequestText -Text $null | Should -BeFalse
        Test-DevToolsRequestText -Text 'Invoke-WebRequest -Uri "https://example.com"' | Should -BeFalse
        Test-DevToolsRequestText -Text (Convert-DevToolsRequest -Text (New-DevToolsText)).Snippet | Should -BeFalse
    }
}

Describe 'Get-JwtInfo' {
    It 'decodes user and expiry' {
        $info = Get-JwtInfo -Token "Bearer $(New-FakeJwt)"
        $info.User | Should -Be 'test@contoso.com'
        $info.Audience | Should -Be 'https://graph.microsoft.com'
        $info.Expires | Should -BeGreaterThan ([DateTimeOffset]::UtcNow)
    }
    It 'returns null for opaque tokens' {
        Get-JwtInfo -Token 'Bearer abc.def' | Should -BeNullOrEmpty
    }
    It 'treats invalid expiration claims as unavailable' {
        (Get-JwtInfo -Token (New-FakeJwt -ExtraClaims @{ exp = 'invalid' })).Expires | Should -BeNullOrEmpty
        (Get-JwtInfo -Token (New-FakeJwt -ExtraClaims @{ exp = 253402300800 })).Expires | Should -BeNullOrEmpty
    }
}

Describe 'Get-GraphClipTokenStatus' {
    It 'shows the UPN domain and a live countdown with local expiry' {
        $token = New-FakeJwt
        $expiry = (Get-JwtInfo -Token $token).Expires
        $status = Get-GraphClipTokenStatus -Token $token -Now $expiry.AddSeconds(-3661)
        $status.Tenant | Should -Be 'contoso.com'
        $status.Upn | Should -Be 'test@contoso.com'
        $status.Countdown | Should -Be '01:01:01'
        $status.ToolTip | Should -Match ([regex]::Escape($expiry.LocalDateTime.ToString('yyyy-MM-dd HH:mm:ss')))
        (Get-GraphClipTokenStatus -Token $token -Now $expiry.AddSeconds(-3660)).Countdown | Should -Be '01:01:00'
        (Get-GraphClipTokenStatus -Token $token -Now $expiry).Countdown | Should -Be 'Expired'
    }

    It 'uses the tenant ID when a UPN is unavailable and handles opaque tokens' {
        $token = New-FakeJwt -ExtraClaims @{ upn = $null; tid = 'tenant-id'; appid = 'app-id' }
        $status = Get-GraphClipTokenStatus -Token $token
        $status.Tenant | Should -Be 'tenant-id'
        $status.Upn | Should -Be 'Unavailable'
        $opaque = Get-GraphClipTokenStatus -Token 'Bearer opaque'
        $opaque.Tenant | Should -Be 'Unavailable'
        $opaque.Upn | Should -Be 'Unavailable'
        $opaque.Countdown | Should -Be 'Unavailable'
        Get-GraphClipTokenStatus -Token $null | Should -BeNullOrEmpty
    }

    It 'keeps long values in the menu but fits the tray tooltip limit' {
        $upn = ('a' * 110) + '@' + ('b' * 80) + '.com'
        $status = Get-GraphClipTokenStatus -Token (New-FakeJwt -ExtraClaims @{ upn = $upn })
        $status.Upn | Should -BeExactly $upn
        $status.Tenant | Should -BeExactly (('b' * 80) + '.com')
        $status.ToolTip.Length | Should -BeLessOrEqual 127
        $status.ToolTip | Should -Match 'Tenant Name: .*\.\.\.'
        $status.ToolTip | Should -Match 'UPN: .*\.\.\.'
        $status.ToolTip | Should -Match 'Token expiration: '
    }

    It 'shows multi-day and unknown expiration values' {
        $token = New-FakeJwt
        $expiry = (Get-JwtInfo -Token $token).Expires
        (Get-GraphClipTokenStatus -Token $token -Now $expiry.AddSeconds(-90061)).Countdown | Should -Be '1d 01:01:01'
        (Get-GraphClipTokenStatus -Token (New-FakeJwt -ExtraClaims @{ exp = 'invalid' })).Countdown | Should -Be 'Unavailable'
    }

    It 'exposes delegated scopes only when the scp claim is a string' {
        (Get-GraphClipTokenStatus -Token (New-FakeJwt -ExtraClaims @{ scp = "User.Read`nGroup.Read.All" })).Scopes |
            Should -BeExactly 'User.Read Group.Read.All'
        (Get-GraphClipTokenStatus -Token (New-FakeJwt -ExtraClaims @{ scp = @('not', 'a string') })).Scopes | Should -BeNullOrEmpty
        (Get-GraphClipTokenStatus -Token 'Bearer opaque').Scopes | Should -BeNullOrEmpty
    }
}

Describe 'Tray token status' {
    It 'updates real tray controls when the stored token and storage mode change' {
        Add-Type -AssemblyName System.Windows.Forms, System.Drawing
        $tokens = $null
        $errors = $null
        $watcher = [System.Management.Automation.Language.Parser]::ParseFile(
            (Join-Path $PSScriptRoot 'GraphClip-Watcher.ps1'), [ref]$tokens, [ref]$errors)
        $update = $watcher.Find({
                param($node)
                $node -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -eq 'Update-TrayState'
            }, $false)
        Invoke-Expression $update.Extent.Text
        $updateScopes = $watcher.Find({
                param($node)
                $node -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -eq 'Update-GraphClipScopesMenu'
            }, $false)
        Invoke-Expression $updateScopes.Extent.Text
        $script:State = @{ Enabled = $true; Original = $null }
        $script:testStorage = 'User'
        $script:testToken = $null
        function Get-GraphClipTokenStorage { $script:testStorage }
        function Get-MsGraphUserToken { $script:testToken }
        function Get-MsGraphMachineToken { $script:testToken }
        function Get-GraphClipCachedTokens {
            param($Scope)
            foreach ($i in 0..2) {
                [pscustomobject]@{ VariableName = @('MSGRAPH_TOKEN', 'MSGRAPH_TOKEN_2', 'MSGRAPH_TOKEN_3')[$i]; Token = $script:testSlots[$Scope][$i] }
            }
        }
        $script:testSlots = @{ User = @($null, $null, $null); Machine = @($null, $null, $null) }

        $iconOn = [System.Drawing.SystemIcons]::Information
        $iconOff = [System.Drawing.SystemIcons]::Warning
        $notifyIcon = [System.Windows.Forms.NotifyIcon]::new()
        $menu = [System.Windows.Forms.ContextMenuStrip]::new()
        $tenantItem = [System.Windows.Forms.ToolStripMenuItem]::new()
        $upnItem = [System.Windows.Forms.ToolStripMenuItem]::new()
        $expiryItem = [System.Windows.Forms.ToolStripMenuItem]::new()
        $scopesMenu = [System.Windows.Forms.ToolStripMenuItem]::new('Scopes')
        $statusSeparator = [System.Windows.Forms.ToolStripSeparator]::new()
        $toggleItem = [System.Windows.Forms.ToolStripMenuItem]::new()
        $restoreItem = [System.Windows.Forms.ToolStripMenuItem]::new()
        $cachedTokensMenu = [System.Windows.Forms.ToolStripMenuItem]::new()
        $cachedTokenScopesItems = @()
        $cachedTokenItems = @(1..3 | ForEach-Object {
                $item = [System.Windows.Forms.ToolStripMenuItem]::new()
                [void]$cachedTokensMenu.DropDownItems.Add($item)
                $scopesItem = [System.Windows.Forms.ToolStripMenuItem]::new("Slot $_ scopes")
                [void]$cachedTokensMenu.DropDownItems.Add($scopesItem)
                $cachedTokenScopesItems += $scopesItem
                $item
            })
        $storageItems = @{
            User    = [System.Windows.Forms.ToolStripMenuItem]::new()
            Machine = [System.Windows.Forms.ToolStripMenuItem]::new()
            Inline  = [System.Windows.Forms.ToolStripMenuItem]::new()
        }
        $menu.Items.AddRange(@($tenantItem, $upnItem, $expiryItem, $scopesMenu, $statusSeparator, $toggleItem, $restoreItem, $cachedTokensMenu))
        try {
            Update-TrayState
            $tenantItem.Available | Should -BeFalse
            $notifyIcon.Text | Should -Be 'GraphClip: watching clipboard'
            $cachedTokensMenu.Text | Should -Be 'Cached tokens (User)'
            $cachedTokenItems[0].Text | Should -Be 'Slot 1: Empty'
            $cachedTokenItems[0].Enabled | Should -BeFalse

            $upn = ('a' * 110) + '@' + ('b' * 80) + '.com'
            $script:testToken = New-FakeJwt -ExtraClaims @{ upn = $upn }
            $script:testSlots.User = @("Bearer $script:testToken", 'Bearer opaque', $null)
            $script:testSlots.Machine = @('Bearer machine', $null, $null)
            Update-TrayState
            $tenantItem.Available | Should -BeTrue
            $upnItem.Text | Should -BeExactly "UPN: $upn"
            $notifyIcon.Text.Length | Should -BeLessOrEqual 127
            $expiryItem.Text | Should -Match '^Token expiration: 0[01]:[0-5]\d:[0-5]\d$'
            $cachedTokenItems[0].Text | Should -Match ([regex]::Escape($upn))
            $cachedTokenItems[0].Text | Should -Not -Match 'Bearer'
            $cachedTokenItems[1].Text | Should -BeExactly 'Slot 2: UPN: Unavailable | Tenant: Unavailable | Expires: Unavailable'
            $cachedTokenItems[1].Enabled | Should -BeTrue
            $cachedTokenItems[2].Enabled | Should -BeFalse

            $script:testStorage = 'Machine'
            Update-TrayState
            $cachedTokensMenu.Text | Should -Be 'Cached tokens (Machine)'
            $cachedTokenItems[0].Tag.Token | Should -BeExactly 'Bearer machine'
            $cachedTokenItems[1].Enabled | Should -BeFalse

            $script:testStorage = 'Inline'
            Update-TrayState
            $tenantItem.Available | Should -BeFalse
            $notifyIcon.Text | Should -Be 'GraphClip: watching clipboard'
            $cachedTokensMenu.Available | Should -BeFalse
            $cachedTokenItems[0].Tag | Should -BeNullOrEmpty

            $scopes = (1..100 | ForEach-Object { "Scope$_.Read" }) -join ' '
            $script:testStorage = 'User'
            $script:testToken = New-FakeJwt -ExtraClaims @{ scp = $scopes }
            $script:testSlots.User = @(
                "Bearer $script:testToken",
                "Bearer $(New-FakeJwt -ExtraClaims @{ scp = 'Other.Read A&B' })",
                "Bearer $(New-FakeJwt -ExtraClaims @{ scp = 'Third.Read' })"
            )
            Update-TrayState
            $scopesMenu.DropDownItems.Count | Should -Be 100
            $scopesMenu.DropDownItems[99].Text | Should -BeExactly 'Scope100.Read'
            $cachedTokenScopesItems[0].DropDownItems.Count | Should -Be 100
            $cachedTokenScopesItems[1].DropDownItems[0].Text | Should -BeExactly 'Other.Read'
            $cachedTokenScopesItems[1].DropDownItems[1].Text | Should -BeExactly 'A&&B'
            $cachedTokenScopesItems[2].DropDownItems[0].Text | Should -BeExactly 'Third.Read'
            $scopeItem = $scopesMenu.DropDownItems[0]
            Update-TrayState
            [object]::ReferenceEquals($scopeItem, $scopesMenu.DropDownItems[0]) | Should -BeTrue
            $script:testSlots.User[1] = 'Bearer opaque'
            $script:testSlots.User[2] = $null
            Update-TrayState
            $cachedTokenScopesItems[1].DropDownItems.Count | Should -Be 1
            $cachedTokenScopesItems[1].DropDownItems[0].Text | Should -BeExactly 'Unavailable'
            $cachedTokenScopesItems[2].Enabled | Should -BeFalse
        } finally {
            $notifyIcon.Dispose()
            $menu.Dispose()
            foreach ($item in $storageItems.Values) { $item.Dispose() }
        }
    }

    It 'copies the selected bearer token and rejects stale or unavailable slots' {
        $tokens = $null
        $errors = $null
        $watcher = [System.Management.Automation.Language.Parser]::ParseFile(
            (Join-Path $PSScriptRoot 'GraphClip-Watcher.ps1'), [ref]$tokens, [ref]$errors)
        $copy = $watcher.Find({
                param($node)
                $node -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -eq 'Copy-GraphClipCachedToken'
            }, $false)
        Invoke-Expression $copy.Extent.Text
        $script:testStorage = 'User'
        $script:testCurrentToken = 'Bearer first'
        $script:testCopied = $null
        $script:testMessage = $null
        $script:testClipboardAvailable = $true
        $notifyIcon = $null
        function Get-GraphClipTokenStorage { $script:testStorage }
        function Get-GraphClipCachedTokens {
            param($Scope)
            [pscustomobject]@{ VariableName = 'MSGRAPH_TOKEN_2'; Token = $script:testCurrentToken }
        }
        function Set-ClipboardTextSafe {
            param($Text)
            if (-not $script:testClipboardAvailable) { return $false }
            $script:testCopied = $Text
            $true
        }
        function Show-GraphClipBalloon { param($Text, $Level, $NotifyIcon) $script:testMessage = $Text }
        function Update-TrayState {}

        $slot = [pscustomobject]@{ Scope = 'User'; VariableName = 'MSGRAPH_TOKEN_2'; Token = 'Bearer first' }
        Add-Type -AssemblyName System.Windows.Forms
        $cachedTokensMenu = [System.Windows.Forms.ToolStripMenuItem]::new()
        $item = [System.Windows.Forms.ToolStripMenuItem]::new('Slot 2')
        $item.Tag = $slot
        [void]$cachedTokensMenu.DropDownItems.Add($item)
        $cachedTokenItems = @($item)
        $scopesItem = [System.Windows.Forms.ToolStripMenuItem]::new('Slot 2 scopes')
        [void]$cachedTokensMenu.DropDownItems.Add($scopesItem)
        $guard = { param([scriptblock]$Action) & $Action }
        $event = $watcher.Find({
                param($node)
                $node -is [System.Management.Automation.Language.InvokeMemberExpressionAst] -and
                $node.Member.Value -eq 'add_DropDownItemClicked' -and
                $node.Expression.Extent.Text -eq '$cachedTokensMenu'
            }, $false)
        try {
            Invoke-Expression $event.Extent.Text
            $item.PerformClick()
            $script:testCopied | Should -BeExactly 'Bearer first'
            $script:testCopied = $null
            $scopesItem.PerformClick()
            $script:testCopied | Should -BeNullOrEmpty
        } finally {
            $cachedTokensMenu.Dispose()
        }
        $script:testCopied = $null
        $script:testCurrentToken = 'Bearer replacement'
        Copy-GraphClipCachedToken -Slot $slot
        $script:testCopied | Should -BeNullOrEmpty
        $script:testMessage | Should -Match 'changed'
        $script:testCurrentToken = $null
        Copy-GraphClipCachedToken -Slot $slot
        $script:testCopied | Should -BeNullOrEmpty
        $script:testCurrentToken = 'Bearer first'
        $script:testStorage = 'Machine'
        Copy-GraphClipCachedToken -Slot $slot
        $script:testCopied | Should -BeNullOrEmpty
        $script:testStorage = 'User'
        $script:testClipboardAvailable = $false
        Copy-GraphClipCachedToken -Slot $slot
        $script:testMessage | Should -Match 'Could not write'
    }
}

Describe 'Token environment cache' {
    BeforeEach {
        $global:GraphClipTestEnvironment = @{ User = @{}; Machine = @{} }
        Mock -ModuleName GraphClip Get-GraphClipEnvironmentVariable {
            param($Name, $Scope)
            $global:GraphClipTestEnvironment[$Scope][$Name]
        }
        Mock -ModuleName GraphClip Set-GraphClipEnvironmentVariable {
            param($Name, $Value, $Scope)
            $global:GraphClipTestEnvironment[$Scope][$Name] = $Value
        }
        Mock -ModuleName GraphClip Test-GraphClipElevated { $true }
    }
    AfterEach { Remove-Variable -Name GraphClipTestEnvironment -Scope Global -ErrorAction SilentlyContinue }

    It 'retains three distinct tokens per scope, reuses duplicates, and replaces the oldest' {
        foreach ($scope in 'User', 'Machine') {
            $names = foreach ($token in 'Bearer a', 'Bearer b', 'Bearer c') {
                if ($scope -eq 'User') { (Set-MsGraphUserToken $token).VariableName }
                else { (Set-MsGraphMachineToken $token).VariableName }
            }
            $names | Should -Be @('MSGRAPH_TOKEN', 'MSGRAPH_TOKEN_2', 'MSGRAPH_TOKEN_3')
            $duplicate = if ($scope -eq 'User') { Set-MsGraphUserToken 'Bearer b' }
            else { Set-MsGraphMachineToken 'Bearer b' }
            $duplicate.Status | Should -Be 'Unchanged'
            $duplicate.VariableName | Should -Be 'MSGRAPH_TOKEN_2'
            $new = if ($scope -eq 'User') { Set-MsGraphUserToken 'Bearer d' }
            else { Set-MsGraphMachineToken 'Bearer d' }
            $new.VariableName | Should -Be 'MSGRAPH_TOKEN'
            InModuleScope GraphClip -Parameters @{ Scope = $scope } {
                param($Scope)
                $global:GraphClipTestEnvironment[$Scope]['MSGRAPH_TOKEN'] | Should -BeExactly 'Bearer d'
                $global:GraphClipTestEnvironment[$Scope]['MSGRAPH_TOKEN_2'] | Should -BeExactly 'Bearer b'
                $global:GraphClipTestEnvironment[$Scope]['MSGRAPH_TOKEN_3'] | Should -BeExactly 'Bearer c'
                $global:GraphClipTestEnvironment[$Scope]['MSGRAPH_TOKEN_ORDER'] | Should -BeExactly 'MSGRAPH_TOKEN_2,MSGRAPH_TOKEN_3,MSGRAPH_TOKEN'
            }
        }
        (Get-MsGraphUserToken) | Should -BeExactly 'Bearer d'
        (Get-MsGraphMachineToken) | Should -BeExactly 'Bearer d'
        (Set-MsGraphUserToken 'Bearer e').VariableName | Should -Be 'MSGRAPH_TOKEN_2'
        (Get-MsGraphUserToken) | Should -BeExactly 'Bearer e'
        (Get-MsGraphMachineToken) | Should -BeExactly 'Bearer d'
    }

    It 'preserves an existing token and isolates the other scope' {
        $global:GraphClipTestEnvironment.User['MSGRAPH_TOKEN'] = 'Bearer existing'
        $result = Set-MsGraphUserToken 'Bearer new'
        $result.VariableName | Should -Be 'MSGRAPH_TOKEN_2'
        InModuleScope GraphClip {
            $global:GraphClipTestEnvironment.User['MSGRAPH_TOKEN'] | Should -BeExactly 'Bearer existing'
            $global:GraphClipTestEnvironment.Machine.Count | Should -Be 0
        }
    }

    It 'lists all three slots from only the requested scope' {
        $global:GraphClipTestEnvironment.User['MSGRAPH_TOKEN_2'] = 'Bearer user'
        $global:GraphClipTestEnvironment.Machine['MSGRAPH_TOKEN'] = 'Bearer machine'
        $slots = @(Get-GraphClipCachedTokens -Scope User)
        $slots.Count | Should -Be 3
        $slots[0].Token | Should -BeNullOrEmpty
        $slots[1].VariableName | Should -Be 'MSGRAPH_TOKEN_2'
        $slots[1].Token | Should -BeExactly 'Bearer user'
        $slots[2].Token | Should -BeNullOrEmpty
        (@(Get-GraphClipCachedTokens -Scope Machine))[0].Token | Should -BeExactly 'Bearer machine'
        { Get-GraphClipCachedTokens -Scope Inline } | Should -Throw
    }

    It 'uses the assigned slot in generated commands' {
        $first = Invoke-GraphClipConversion -Text (New-DevToolsText -Token 'Bearer a') -TokenStorage User
        $second = Invoke-GraphClipConversion -Text (New-DevToolsText -Token 'Bearer b') -TokenStorage User
        $again = Invoke-GraphClipConversion -Text (New-DevToolsText -Token 'Bearer a') -TokenStorage User
        $machine = Invoke-GraphClipConversion -Text (New-DevToolsText -Token 'Bearer a') -TokenStorage Machine
        $first.Snippet | Should -Match "GetEnvironmentVariable\('MSGRAPH_TOKEN', 'User'\)"
        $second.Snippet | Should -Match "GetEnvironmentVariable\('MSGRAPH_TOKEN_2', 'User'\)"
        $again.Snippet | Should -Match "GetEnvironmentVariable\('MSGRAPH_TOKEN', 'User'\)"
        $machine.Snippet | Should -Match "GetEnvironmentVariable\('MSGRAPH_TOKEN', 'Machine'\)"
    }

    It 'imports an elevated machine token into the next cache slot' {
        $global:GraphClipTestEnvironment.Machine['MSGRAPH_TOKEN'] = 'Bearer existing'
        $pendingPath = Join-Path $TestDrive 'AppData\Local\GraphClip\pending.token'
        $null = New-Item -ItemType Directory -Path (Split-Path $pendingPath) -Force
        Set-Content -LiteralPath $pendingPath -Value 'Bearer new'
        Import-MsGraphMachineToken -PendingPath $pendingPath
        $global:GraphClipTestEnvironment.Machine['MSGRAPH_TOKEN'] | Should -BeExactly 'Bearer existing'
        $global:GraphClipTestEnvironment.Machine['MSGRAPH_TOKEN_2'] | Should -BeExactly 'Bearer new'
        $pendingPath | Should -Not -Exist
    }

    It 'does not alter a request body containing an environment-variable expression' {
        $null = Invoke-GraphClipConversion -Text (New-DevToolsText -Token 'Bearer a') -TokenStorage User
        $body = "[Environment]::GetEnvironmentVariable('MSGRAPH_TOKEN', 'User')"
        $result = Invoke-GraphClipConversion -Text (New-DevToolsText -Token 'Bearer b' -Method POST -Body $body) -TokenStorage User
        $result.Snippet | Should -Match "Authorization = \[Environment\]::GetEnvironmentVariable\('MSGRAPH_TOKEN_2', 'User'\)"
        $result.Snippet.Contains("GetEnvironmentVariable(''MSGRAPH_TOKEN'', ''User'')") | Should -BeTrue
    }

    It 'reports invalid cache metadata instead of overwriting tokens' {
        $global:GraphClipTestEnvironment.User['MSGRAPH_TOKEN_ORDER'] = 'unexpected'
        $result = Set-MsGraphUserToken 'Bearer a'
        $result.Status | Should -Be 'Error'
        $result.Message | Should -Match 'Invalid token cache order'
    }
}

Describe 'Token storage setting' {
    BeforeAll {
        $settingsPath = Join-Path $TestDrive 'GraphClip\settings.json'
        InModuleScope GraphClip -Parameters @{ Path = $settingsPath } { param($Path) $script:SettingsPath = $Path }
    }

    It 'defaults to Machine and persists the selected mode' {
        Get-GraphClipTokenStorage | Should -Be 'Machine'
        Set-GraphClipTokenStorage -Mode Inline
        Get-GraphClipTokenStorage | Should -Be 'Inline'
        Set-GraphClipTokenStorage -Mode User
        Get-GraphClipTokenStorage | Should -Be 'User'
    }

    It 'falls back to Machine for an invalid saved value' {
        Set-Content -LiteralPath $settingsPath -Value '{"TokenStorage":"Registry"}'
        Get-GraphClipTokenStorage | Should -Be 'Machine'
    }
}

Describe 'Import-MsGraphMachineToken' {
    It 'rejects unexpected paths and malformed tokens without writing the machine variable' {
        $badPath = Join-Path $TestDrive 'pending.token'
        Set-Content -LiteralPath $badPath -Value 'Bearer abc'
        { Import-MsGraphMachineToken -PendingPath $badPath } | Should -Throw '*Unexpected pending file path*'

        $pendingPath = Join-Path $TestDrive 'AppData\Local\GraphClip\pending.token'
        $null = New-Item -ItemType Directory -Path (Split-Path $pendingPath) -Force
        Set-Content -LiteralPath $pendingPath -Value 'Bearer a b;calc'
        { Import-MsGraphMachineToken -PendingPath $pendingPath } | Should -Throw '*invalid format*'
        $pendingPath | Should -Not -Exist
    }

    It 'is invoked by the generated elevation command line' {
        $pendingPath = Join-Path $TestDrive "it's\AppData\Local\GraphClip\pending.token"
        $null = New-Item -ItemType Directory -Path (Split-Path $pendingPath) -Force
        Set-Content -LiteralPath $pendingPath -Value 'Bearer a b;calc'
        $arguments = InModuleScope GraphClip -Parameters @{ Path = $pendingPath } {
            param($Path) Get-MachineTokenElevationArgument -PendingPath $Path
        }
        & ([Environment]::ProcessPath) @arguments
        $LASTEXITCODE | Should -Be 1
        $pendingPath | Should -Not -Exist
    }
}

Describe 'Invoke-GraphClipConversion' {
    BeforeAll {
        $settingsPath = Join-Path $TestDrive 'GraphClip\settings.json'
        InModuleScope GraphClip -Parameters @{ Path = $settingsPath } { param($Path) $script:SettingsPath = $Path }
    }

    It 'stores the token in the variable of the saved storage mode' {
        Mock -ModuleName GraphClip Set-MsGraphMachineToken { [pscustomobject]@{ Status = 'Updated'; Message = 'ok'; VariableName = 'MSGRAPH_TOKEN' } }
        Mock -ModuleName GraphClip Set-MsGraphUserToken { [pscustomobject]@{ Status = 'Updated'; Message = 'ok'; VariableName = 'MSGRAPH_TOKEN' } }
        Set-GraphClipTokenStorage -Mode Machine
        (Invoke-GraphClipConversion -Text (New-DevToolsText)).Message | Should -Match 'machine variable'
        Should -Invoke -ModuleName GraphClip Set-MsGraphMachineToken -Times 1 -Exactly
        Should -Invoke -ModuleName GraphClip Set-MsGraphUserToken -Times 0

        Set-GraphClipTokenStorage -Mode User
        (Invoke-GraphClipConversion -Text (New-DevToolsText)).Message | Should -Match 'user variable'
        Should -Invoke -ModuleName GraphClip Set-MsGraphUserToken -Times 1 -Exactly
    }

    It 'does not store the token anywhere in Inline mode' {
        Mock -ModuleName GraphClip Set-MsGraphMachineToken { throw 'must not be called' }
        Mock -ModuleName GraphClip Set-MsGraphUserToken { throw 'must not be called' }
        $jwt = New-FakeJwt
        $result = Invoke-GraphClipConversion -Text (New-DevToolsText -Token "Bearer $jwt") -TokenStorage Inline
        $result.Success | Should -BeTrue
        $result.Level | Should -Be 'Info'
        $result.Snippet.Contains($jwt) | Should -BeTrue
    }

    It 'returns a snippet and an Info message when the token was saved' {
        Mock -ModuleName GraphClip Set-MsGraphUserToken { [pscustomobject]@{ Status = 'Updated'; Message = 'ok'; VariableName = 'MSGRAPH_TOKEN' } }
        $result = Invoke-GraphClipConversion -Text (New-DevToolsText) -TokenStorage User
        $result.Success | Should -BeTrue
        $result.Level | Should -Be 'Info'
        $result.Snippet | Should -Match '^Invoke-RestMethod '
        $result.Snippet | Should -Not -Match 'Bearer'
    }

    It 'still returns the snippet but warns when the token could not be saved' {
        Mock -ModuleName GraphClip Set-MsGraphMachineToken { [pscustomobject]@{ Status = 'Error'; Message = 'write denied' } }
        $result = Invoke-GraphClipConversion -Text (New-DevToolsText) -TokenStorage Machine
        $result.Success | Should -BeTrue
        $result.Level | Should -Be 'Warning'
        $result.Message | Should -Match 'NOT saved'
    }

    It 'does not touch the token for text that is not a Graph request' {
        Mock -ModuleName GraphClip Set-MsGraphMachineToken { throw 'must not be called' }
        Mock -ModuleName GraphClip Set-MsGraphUserToken { throw 'must not be called' }
        $result = Invoke-GraphClipConversion -Text 'just some text'
        $result.Success | Should -BeFalse
        $result.Snippet | Should -BeNullOrEmpty
        Should -Invoke -ModuleName GraphClip Set-MsGraphMachineToken -Times 0
        Should -Invoke -ModuleName GraphClip Set-MsGraphUserToken -Times 0
    }
}
