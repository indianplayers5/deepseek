<#
.SYNOPSIS
    DeepSeek Console – browser‑based AI assistant with file/system control.
    Place in C:\DeepSeek\ with launch.bat and config.json.
#>

param(
    [int]$Port = 8080
)

# --- Load Config -------------------------------------------------------------
$configPath = Join-Path $PSScriptRoot "config.json"
if (-not (Test-Path $configPath)) {
    Write-Host "Creating default config.json ..."
    @{
        api_key = ""
        base_dir = "C:\DeepSeek"
        allow_profile_access = $false
        auto_approve = $false
        update_url = "https://raw.githubusercontent.com/indianplayers5/deepseek/main/DeepSeekConsole.ps1"
        port = 8080
        protected_paths = @("C:\Windows", "C:\Program Files", "C:\Program Files (x86)", "C:\System Volume Information")
    } | ConvertTo-Json -Depth 5 | Set-Content $configPath
    Write-Host "Please edit C:\DeepSeek\config.json and add your API key, then restart." -ForegroundColor Yellow
    exit
}
$config = Get-Content $configPath -Raw | ConvertFrom-Json
$apiKey = $config.api_key
if (-not $apiKey) {
    Write-Host "ERROR: No API key in config.json" -ForegroundColor Red
    exit
}
$baseDir = $config.base_dir
$allowProfile = $config.allow_profile_access
$autoApprove = $config.auto_approve
$updateUrl = $config.update_url
$protectedPaths = $config.protected_paths
$port = $config.port
$ErrorActionPreference = "Stop"

# --- Self-Update Check -------------------------------------------------------
function Update-Self {
    if (-not $updateUrl) { return }
    try {
        Write-Host "Checking for updates..." -ForegroundColor Cyan
        $remote = Invoke-RestMethod -Uri $updateUrl -TimeoutSec 10
        $local = Get-Content $PSCommandPath -Raw
        if ($remote -ne $local) {
            Write-Host "New version available. Updating and restarting..." -ForegroundColor Yellow
            $remote | Set-Content $PSCommandPath -Force
            Start-Sleep 2
            & $PSCommandPath @PSBoundParameters
            exit
        }
    } catch {
        Write-Host "Update check failed: $_" -ForegroundColor DarkYellow
    }
}
Update-Self

# --- Memory & Tools ----------------------------------------------------------
$memoryFile = Join-Path $PSScriptRoot "memory.json"
if (-not (Test-Path $memoryFile)) { @() | ConvertTo-Json | Set-Content $memoryFile }
$memories = Get-Content $memoryFile -Raw | ConvertFrom-Json

$customToolsDir = Join-Path $PSScriptRoot "tools"
if (-not (Test-Path $customToolsDir)) { New-Item -ItemType Directory $customToolsDir | Out-Null }
$customToolsFile = Join-Path $customToolsDir "custom_tools.ps1"
if (Test-Path $customToolsFile) { . $customToolsFile }  # load user-defined functions

# Base tools definition
$tools = [System.Collections.ArrayList]@(
    @{
        type = "function"
        function = @{
            name = "list_files"
            description = "List files/folders in a directory (relative to base or profile if allowed)."
            parameters = @{
                type = "object"
                properties = @{
                    path = @{ type = "string"; description = "Path relative to base dir, or '~' for profile." }
                }
                required = @("path")
            }
        }
    },
    @{
        type = "function"
        function = @{
            name = "read_file"
            description = "Read a file (max 5000 chars)."
            parameters = @{
                type = "object"
                properties = @{
                    path = @{ type = "string" }
                }
                required = @("path")
            }
        }
    },
    @{
        type = "function"
        function = @{
            name = "write_file"
            description = "Create or overwrite a file."
            parameters = @{
                type = "object"
                properties = @{
                    path = @{ type = "string" }
                    content = @{ type = "string" }
                }
                required = @("path", "content")
            }
        }
    },
    @{
        type = "function"
        function = @{
            name = "run_command"
            description = "Execute a shell command."
            parameters = @{
                type = "object"
                properties = @{
                    command = @{ type = "string" }
                }
                required = @("command")
            }
        }
    },
    @{
        type = "function"
        function = @{
            name = "update_memory"
            description = "Add a fact to permanent memory."
            parameters = @{
                type = "object"
                properties = @{
                    memory = @{ type = "string" }
                }
                required = @("memory")
            }
        }
    },
    @{
        type = "function"
        function = @{
            name = "add_custom_tool"
            description = "Add a new PowerShell function as a tool (requires user approval)."
            parameters = @{
                type = "object"
                properties = @{
                    function_code = @{ type = "string"; description = "PowerShell function definition (without 'function' wrapper, just the body). The function name will be used as the tool name." }
                    description = @{ type = "string" }
                }
                required = @("function_code", "description")
            }
        }
    }
)

# Add any custom tools loaded from file as entries if they aren't already defined
# We'll handle this when we dynamically reload.

# --- Safety Helpers -----------------------------------------------------------
function Test-ProtectedPath($path) {
    $resolved = (Resolve-Path $path -ErrorAction SilentlyContinue).Path
    if (-not $resolved) { return $false }
    foreach ($p in $protectedPaths) {
        if ($resolved.StartsWith($p, [System.StringComparison]::OrdinalIgnoreCase)) {
            return $true
        }
    }
    return $false
}

function Get-SafePath($relativePath) {
    # Allow '~' as alias for user profile if allowed
    if ($relativePath -eq '~' -and $allowProfile) {
        return $env:USERPROFILE
    }
    # Block absolute paths and parent traversal
    if ([System.IO.Path]::IsPathRooted($relativePath) -or $relativePath -match '\.\.') {
        throw "Only relative paths without '..' are allowed."
    }
    $full = Join-Path $baseDir $relativePath | Resolve-Path -ErrorAction Stop
    if ($allowProfile) {
        # also allow if inside user profile
        if (-not ($full.Path.StartsWith((Resolve-Path $baseDir).Path, [StringComparison]::OrdinalIgnoreCase) -or 
                  $full.Path.StartsWith($env:USERPROFILE, [StringComparison]::OrdinalIgnoreCase))) {
            throw "Access outside permitted directories."
        }
    } else {
        if (-not $full.Path.StartsWith((Resolve-Path $baseDir).Path, [StringComparison]::OrdinalIgnoreCase)) {
            throw "Access outside base directory."
        }
    }
    return $full.Path
}

# --- Tool Execution -----------------------------------------------------------
function Invoke-Tool($toolCall) {
    $name = $toolCall.function.name
    $args = $toolCall.function.arguments | ConvertFrom-Json
    switch ($name) {
        "list_files" {
            $path = Get-SafePath $args.path
            if (-not (Test-Path $path)) { return "Path not found." }
            Get-ChildItem $path | ForEach-Object { $_.Name } | Out-String
        }
        "read_file" {
            $path = Get-SafePath $args.path
            if (-not (Test-Path $path -PathType Leaf)) { return "File not found." }
            $content = Get-Content $path -Raw -ErrorAction Stop
            if ($content.Length -gt 5000) { $content = $content.Substring(0,5000) + "`n... [truncated]" }
            return $content
        }
        "write_file" {
            $path = Get-SafePath $args.path
            if (Test-ProtectedPath $path) {
                # always require explicit confirmation for protected paths
                $decision = Show-ConfirmationDialog "Write to PROTECTED path: $path" $true
                if (-not $decision) { return "Denied." }
            } elseif (-not $autoApprove) {
                $decision = Show-ConfirmationDialog "Write file: $path" $false
                if (-not $decision) { return "Denied." }
            }
            New-Item -Path (Split-Path $path -Parent) -ItemType Directory -Force | Out-Null
            Set-Content $path $args.content -Encoding UTF8
            return "Written."
        }
        "run_command" {
            $cmd = $args.command
            # Check if command touches protected paths (heuristic)
            $danger = $false
            foreach ($p in $protectedPaths) { if ($cmd -match [regex]::Escape($p)) { $danger = $true } }
            if ($danger -and -not $autoApprove) {
                $decision = Show-ConfirmationDialog "Command touches protected path: $cmd" $true
                if (-not $decision) { return "Denied." }
            } elseif (-not $autoApprove) {
                $decision = Show-ConfirmationDialog "Run command: $cmd" $false
                if (-not $decision) { return "Denied." }
            }
            try {
                $res = Invoke-Expression $cmd 2>&1 | Out-String
                return if ($res) { $res } else { "(no output)" }
            } catch { return "Error: $_" }
        }
        "update_memory" {
            $mem = $args.memory
            $memories += $mem
            $memories | ConvertTo-Json | Set-Content $memoryFile
            return "Memory updated."
        }
        "add_custom_tool" {
            $code = $args.function_code
            $desc = $args.description
            # Extract function name
            if ($code -match 'function\s+(\w+)\s*{') {
                $funcName = $Matches[1]
            } else {
                return "Invalid function code."
            }
            # Confirm with user
            $decision = Show-ConfirmationDialog "Add custom tool '$funcName': $desc" $false
            if (-not $decision) { return "Denied." }
            # Save to custom_tools.ps1
            $fullFunc = "function $funcName {`n$code`n}"
            Add-Content $customToolsFile "`n$fullFunc"
            # Reload
            . $customToolsFile
            # Add to live tools list
            $newTool = @{
                type = "function"
                function = @{
                    name = $funcName
                    description = $desc
                    parameters = @{ type = "object"; properties = @{}; required = @() }
                }
            }
            $tools.Add($newTool) | Out-Null
            return "Tool '$funcName' added and loaded."
        }
        default {
            # Check if a custom tool function exists in current session
            if (Get-Command $name -ErrorAction SilentlyContinue) {
                # Invoke dynamically (pass args as hashtable)
                $params = @{}
                $args.PSObject.Properties | ForEach-Object { $params[$_.Name] = $_.Value }
                return & $name @params
            }
            return "Unknown tool."
        }
    }
}

# --- Browser Confirmation -----------------------------------------------------
# We'll use a simple polling mechanism: when a confirmation is needed, the web 
# request will hold until the user clicks a button in the UI. We'll implement 
# this with a global queue and a long-polling endpoint.

$global:PendingConfirmations = @{}  # id -> response

function Show-ConfirmationDialog($message, $isProtected) {
    $id = [guid]::NewGuid().ToString()
    $global:PendingConfirmations[$id] = $null
    # The web request thread will wait here until the UI responds
    while ($null -eq $global:PendingConfirmations[$id]) {
        Start-Sleep -Milliseconds 200
    }
    $result = $global:PendingConfirmations[$id]
    $global:PendingConfirmations.Remove($id)
    return $result
}

# --- DeepSeek API Call --------------------------------------------------------
function Invoke-DeepSeek($messages, $useTools = $true) {
    $body = @{
        model = "deepseek-chat"
        messages = $messages
    }
    if ($useTools) { $body.tools = $tools; $body.tool_choice = "auto" }
    $json = $body | ConvertTo-Json -Depth 10
    $headers = @{
        "Authorization" = "Bearer $apiKey"
        "Content-Type" = "application/json"
    }
    $response = Invoke-RestMethod -Uri "https://api.deepseek.com/v1/chat/completions" `
                                  -Method Post -Headers $headers -Body $json
    return $response.choices[0].message
}

# --- Conversation Management --------------------------------------------------
$convDir = Join-Path $PSScriptRoot "conversations"
if (-not (Test-Path $convDir)) { New-Item -ItemType Directory $convDir | Out-Null }

function Get-ConversationList {
    Get-ChildItem $convDir -Filter *.json | ForEach-Object {
        $data = Get-Content $_.FullName -Raw | ConvertFrom-Json
        [PSCustomObject]@{
            id = $_.BaseName
            title = $data.title
            created = $_.CreationTime.ToString("yyyy-MM-dd HH:mm")
        }
    } | Sort-Object created -Descending
}

function New-Conversation {
    $id = Get-Date -Format "yyyy-MM-dd_HH-mm-ss"
    $title = "New Chat $id"
    $path = Join-Path $convDir "$id.json"
    @{
        title = $title
        messages = @(
            @{ role = "system"; content = "You are a helpful console assistant. Memory: $($memories -join '; ')" }
        )
        created = (Get-Date).ToString("o")
    } | ConvertTo-Json -Depth 10 | Set-Content $path
    return $id
}

function Load-Conversation($id) {
    $path = Join-Path $convDir "$id.json"
    if (-not (Test-Path $path)) { return $null }
    Get-Content $path -Raw | ConvertFrom-Json
}

function Save-Conversation($id, $data) {
    $path = Join-Path $convDir "$id.json"
    $data | ConvertTo-Json -Depth 10 | Set-Content $path
}

function Rename-Conversation($id, $newTitle) {
    $data = Load-Conversation $id
    if ($data) { $data.title = $newTitle; Save-Conversation $id $data }
}

function Delete-Conversation($id) {
    $path = Join-Path $convDir "$id.json"
    if (Test-Path $path) { Remove-Item $path }
}

# --- HTTP Server --------------------------------------------------------------
$listener = New-Object System.Net.HttpListener
$listener.Prefixes.Add("http://localhost:$port/")
$listener.Start()
Write-Host "🌐 DeepSeek Console running at http://localhost:$port" -ForegroundColor Green
Start-Process "http://localhost:$port"

# In-memory session state
$currentConvId = $null
$messages = $null

# HTML content (embedded)
$htmlPage = @"
<!DOCTYPE html>
<html>
<head>
<meta charset="utf-8">
<title>DeepSeek Console</title>
<style>
    body { display: flex; height: 100vh; margin: 0; font-family: 'Segoe UI', sans-serif; background: #1e1e1e; color: #d4d4d4; }
    #sidebar { width: 250px; background: #252526; border-right: 1px solid #3e3e42; display: flex; flex-direction: column; }
    #sidebar h3 { padding: 10px; margin: 0; border-bottom: 1px solid #3e3e42; }
    #conv-list { flex: 1; overflow-y: auto; padding: 5px; }
    .conv-item { padding: 8px; cursor: pointer; border-radius: 4px; margin: 2px; display: flex; justify-content: space-between; }
    .conv-item:hover { background: #2a2d2e; }
    .conv-item.active { background: #094771; }
    .conv-item button { background: none; border: none; color: #ccc; cursor: pointer; }
    #main { flex: 1; display: flex; flex-direction: column; }
    #chat { flex: 1; overflow-y: auto; padding: 10px; }
    .msg { margin: 8px 0; }
    .user { color: #569cd6; }
    .assistant { color: #ce9178; }
    .tool { color: #6a9955; font-style: italic; }
    #input-area { display: flex; padding: 10px; border-top: 1px solid #3e3e42; }
    #userInput { flex: 1; padding: 8px; background: #3c3c3c; color: white; border: 1px solid #555; }
    #auto-approve-label { margin-left: 10px; color: #ccc; font-size: 0.9em; }
    #confirm-box { position: fixed; top: 30%; left: 50%; transform: translate(-50%, -50%); background: #333; border: 1px solid #f00; padding: 20px; z-index: 100; display: none; }
    #confirm-message { margin-bottom: 10px; }
</style>
</head>
<body>
<div id="sidebar">
    <h3>Conversations</h3>
    <div id="conv-list"></div>
    <button onclick="newConversation()">+ New Chat</button>
    <label id="auto-approve-label"><input type="checkbox" id="autoApproveChk"> Auto-approve safe actions</label>
    <div id="confirm-box">
        <div id="confirm-message"></div>
        <button onclick="confirmAction(true)">Allow</button>
        <button onclick="confirmAction(false)">Deny</button>
    </div>
</div>
<div id="main">
    <div id="chat"></div>
    <div id="input-area">
        <input type="text" id="userInput" placeholder="Type your request..." autofocus>
    </div>
</div>
<script>
    // State
    let currentConvId = null;
    let pendingConfirmId = null;

    // UI helpers
    function appendChat(text, cls) {
        const div = document.createElement('div');
        div.className = 'msg ' + cls;
        div.textContent = text;
        document.getElementById('chat').appendChild(div);
        document.getElementById('chat').scrollTop = document.getElementById('chat').scrollHeight;
    }

    async function fetchJSON(url, options = {}) {
        const res = await fetch(url, options);
        return await res.json();
    }

    // Load conversation list
    async function loadConversationList() {
        const list = await fetchJSON('/conversations');
        const container = document.getElementById('conv-list');
        container.innerHTML = '';
        list.forEach(conv => {
            const div = document.createElement('div');
            div.className = 'conv-item' + (conv.id === currentConvId ? ' active' : '');
            div.innerHTML = `<span>${conv.title}</span><button onclick="event.stopPropagation(); deleteConversation('${conv.id}')">🗑</button>`;
            div.onclick = () => loadConversation(conv.id);
            container.appendChild(div);
        });
    }

    async function newConversation() {
        const id = await fetchJSON('/new');
        currentConvId = id;
        await loadConversation(id);
        loadConversationList();
    }

    async function loadConversation(id) {
        currentConvId = id;
        const data = await fetchJSON('/load?id=' + id);
        document.getElementById('chat').innerHTML = '';
        data.messages.forEach(m => {
            if (m.role === 'user') appendChat('You: ' + m.content, 'user');
            else if (m.role === 'assistant') appendChat('Assistant: ' + m.content, 'assistant');
        });
        loadConversationList();
    }

    async function deleteConversation(id) {
        if (confirm('Delete conversation?')) {
            await fetchJSON('/delete?id=' + id);
            if (currentConvId === id) {
                currentConvId = null;
                document.getElementById('chat').innerHTML = '';
            }
            loadConversationList();
        }
    }

    // Auto approve toggle
    document.getElementById('autoApproveChk').addEventListener('change', async (e) => {
        await fetchJSON('/config', {
            method: 'POST',
            headers: {'Content-Type': 'application/json'},
            body: JSON.stringify({auto_approve: e.target.checked})
        });
    });

    // Check for pending confirmations periodically
    setInterval(async () => {
        const res = await fetchJSON('/pending');
        if (res && res.id) {
            pendingConfirmId = res.id;
            document.getElementById('confirm-message').textContent = res.message;
            document.getElementById('confirm-box').style.display = 'block';
        }
    }, 1000);

    function confirmAction(allow) {
        if (pendingConfirmId) {
            fetchJSON('/confirm', {
                method: 'POST',
                headers: {'Content-Type': 'application/json'},
                body: JSON.stringify({id: pendingConfirmId, allow: allow})
            });
            pendingConfirmId = null;
            document.getElementById('confirm-box').style.display = 'none';
        }
    }

    // Send message
    async function sendMessage() {
        const input = document.getElementById('userInput');
        const msg = input.value.trim();
        if (!msg || !currentConvId) return;
        appendChat('You: ' + msg, 'user');
        input.value = '';
        const res = await fetchJSON('/chat', {
            method: 'POST',
            headers: {'Content-Type': 'application/json'},
            body: JSON.stringify({message: msg, convId: currentConvId})
        });
        appendChat('Assistant: ' + res.reply, 'assistant');
    }

    document.getElementById('userInput').addEventListener('keydown', (e) => {
        if (e.key === 'Enter') sendMessage();
    });

    // Initialize
    (async () => {
        await loadConversationList();
        if (!currentConvId) {
            await newConversation();
        }
        // Load auto approve state
        const config = await fetchJSON('/config');
        document.getElementById('autoApproveChk').checked = config.auto_approve;
    })();
</script>
</body>
</html>
"@

# --- Request Handlers --------------------------------------------------------
while ($listener.IsListening) {
    $context = $listener.GetContext()
    $request = $context.Request
    $response = $context.Response
    $response.ContentType = "application/json"

    $path = $request.Url.AbsolutePath
    $method = $request.HttpMethod

    try {
        switch -Regex ($path) {
            "^/$" {
                # Serve HTML
                $response.ContentType = "text/html"
                $bytes = [Text.Encoding]::UTF8.GetBytes($htmlPage)
                $response.OutputStream.Write($bytes, 0, $bytes.Length)
            }
            "^/conversations$" {
                if ($method -eq "GET") {
                    $list = Get-ConversationList
                    $json = $list | ConvertTo-Json
                    $bytes = [Text.Encoding]::UTF8.GetBytes($json)
                    $response.OutputStream.Write($bytes, 0, $bytes.Length)
                }
            }
            "^/new$" {
                $id = New-Conversation
                $bytes = [Text.Encoding]::UTF8.GetBytes("`"$id`"")
                $response.OutputStream.Write($bytes, 0, $bytes.Length)
            }
            "^/load$" {
                $id = $request.QueryString["id"]
                $data = Load-Conversation $id
                if ($data) {
                    $messages = [System.Collections.ArrayList]$data.messages
                    $currentConvId = $id
                    $json = ($data | ConvertTo-Json -Depth 10)
                } else {
                    $json = '{"error":"not found"}'
                }
                $bytes = [Text.Encoding]::UTF8.GetBytes($json)
                $response.OutputStream.Write($bytes, 0, $bytes.Length)
            }
            "^/delete$" {
                $id = $request.QueryString["id"]
                Delete-Conversation $id
                $bytes = [Text.Encoding]::UTF8.GetBytes('{"status":"ok"}')
                $response.OutputStream.Write($bytes, 0, $bytes.Length)
            }
            "^/config$" {
                if ($method -eq "GET") {
                    $configObj = @{
                        auto_approve = $autoApprove
                        allow_profile = $allowProfile
                        base_dir = $baseDir
                    }
                    $json = $configObj | ConvertTo-Json
                    $bytes = [Text.Encoding]::UTF8.GetBytes($json)
                    $response.OutputStream.Write($bytes, 0, $bytes.Length)
                } elseif ($method -eq "POST") {
                    $reader = New-Object System.IO.StreamReader($request.InputStream)
                    $body = $reader.ReadToEnd() | ConvertFrom-Json
                    if ($body.auto_approve -eq $true -or $body.auto_approve -eq $false) {
                        $autoApprove = $body.auto_approve
                        $config.auto_approve = $autoApprove
                        $config | ConvertTo-Json -Depth 5 | Set-Content $configPath
                    }
                    $bytes = [Text.Encoding]::UTF8.GetBytes('{"status":"ok"}')
                    $response.OutputStream.Write($bytes, 0, $bytes.Length)
                }
            }
            "^/chat$" {
                if ($method -ne "POST") { $response.StatusCode = 405; break }
                $reader = New-Object System.IO.StreamReader($request.InputStream)
                $body = $reader.ReadToEnd() | ConvertFrom-Json
                $userMsg = $body.message
                $convId = $body.convId

                # Load conversation if not already
                if ($convId -ne $currentConvId) {
                    $data = Load-Conversation $convId
                    $messages = [System.Collections.ArrayList]$data.messages
                    $currentConvId = $convId
                }

                $messages.Add(@{ role = "user"; content = $userMsg }) | Out-Null

                # First API call
                $assistantMsg = Invoke-DeepSeek $messages
                if (-not $assistantMsg.tool_calls) {
                    $reply = $assistantMsg.content
                    $messages.Add(@{ role = "assistant"; content = $reply }) | Out-Null
                } else {
                    $messages.Add(@{ role = "assistant"; content = $assistantMsg.content; tool_calls = $assistantMsg.tool_calls }) | Out-Null
                    foreach ($tc in $assistantMsg.tool_calls) {
                        Write-Host "⚙️  Tool: $($tc.function.name)($($tc.function.arguments))" -ForegroundColor Green
                        $toolResult = Invoke-Tool $tc
                        $messages.Add(@{
                            role = "tool"
                            tool_call_id = $tc.id
                            content = if ($toolResult.Length -gt 3000) { $toolResult.Substring(0,3000) } else { $toolResult }
                        }) | Out-Null
                    }
                    # Second call
                    $finalMsg = Invoke-DeepSeek $messages
                    $reply = $finalMsg.content
                    $messages.Add(@{ role = "assistant"; content = $reply }) | Out-Null
                }

                # Save conversation
                $convData = @{
                    title = (Get-ConversationList | Where-Object { $_.id -eq $convId }).title
                    messages = $messages
                    created = (Load-Conversation $convId).created
                }
                Save-Conversation $convId $convData

                # Respond
                $resp = @{ reply = $reply } | ConvertTo-Json
                $bytes = [Text.Encoding]::UTF8.GetBytes($resp)
                $response.OutputStream.Write($bytes, 0, $bytes.Length)
            }
            "^/pending$" {
                # Return first pending confirmation
                if ($global:PendingConfirmations.Count -gt 0) {
                    $id = $global:PendingConfirmations.Keys | Select-Object -First 1
                    $msg = "Confirmation needed for: (details from context?)"  # we need a better system
                    # We'll store a descriptive message with the confirmation
                    # For now, just pass a generic message
                    $json = @{ id = $id; message = "Action requires your approval." } | ConvertTo-Json
                } else {
                    $json = '{"none":true}'
                }
                $bytes = [Text.Encoding]::UTF8.GetBytes($json)
                $response.OutputStream.Write($bytes, 0, $bytes.Length)
            }
            "^/confirm$" {
                $reader = New-Object System.IO.StreamReader($request.InputStream)
                $body = $reader.ReadToEnd() | ConvertFrom-Json
                $id = $body.id
                $allow = $body.allow
                if ($global:PendingConfirmations.ContainsKey($id)) {
                    $global:PendingConfirmations[$id] = $allow
                }
                $bytes = [Text.Encoding]::UTF8.GetBytes('{"status":"ok"}')
                $response.OutputStream.Write($bytes, 0, $bytes.Length)
            }
            default {
                $response.StatusCode = 404
            }
        }
    } catch {
        $response.StatusCode = 500
        $errMsg = $_.Exception.Message
        $bytes = [Text.Encoding]::UTF8.GetBytes("{`"error`":`"$errMsg`"}")
        $response.OutputStream.Write($bytes, 0, $bytes.Length)
    } finally {
        $response.Close()
    }
}
