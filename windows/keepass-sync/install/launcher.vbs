Option Explicit
Dim shell, files, root, pwsh, command, argument, hosts, folder, candidate
Set shell = CreateObject("WScript.Shell")
Set files = CreateObject("Scripting.FileSystemObject")
root = files.GetParentFolderName(files.GetParentFolderName(WScript.ScriptFullName))
hosts = shell.ExpandEnvironmentStrings("%LOCALAPPDATA%") & "\Programs\PowerShell"
Function Supported(path)
    Supported = False
    If files.FileExists(path) Then
        Supported = (shell.Run("""" & path & """ -NoProfile -NonInteractive -Command ""if ($PSVersionTable.PSVersion.Major -lt 7 -or ($PSVersionTable.PSVersion.Major -eq 7 -and $PSVersionTable.PSVersion.Minor -lt 4)) { exit 1 }""", 0, True) = 0)
    End If
End Function

pwsh = hosts & "\7\pwsh.exe"
If files.FolderExists(hosts) Then
    For Each folder In files.GetFolder(hosts).SubFolders
        If Left(folder.Name, 2) = "7." Then
            If Supported(pwsh) Then Exit For
            pwsh = ""
            candidate = folder.Path & "\pwsh.exe"
            If Supported(candidate) Then
                pwsh = candidate
                Exit For
            End If
        End If
    Next
End If
If Not Supported(pwsh) Then
    candidate = shell.ExpandEnvironmentStrings("%LOCALAPPDATA%") & "\Microsoft\WinGet\Links\pwsh.exe"
    If Supported(candidate) Then pwsh = candidate
End If
If Not Supported(pwsh) Then
    candidate = shell.ExpandEnvironmentStrings("%ProgramFiles%") & "\PowerShell\7\pwsh.exe"
    If Supported(candidate) Then pwsh = candidate
End If
If Not Supported(pwsh) Then
    MsgBox "PowerShell 7 missing. Run install.cmd again.", 48, "KeePass Sync"
    WScript.Quit 1
End If
command = """" & pwsh & """ -NoLogo -NoProfile -NonInteractive -STA -WindowStyle Hidden -ExecutionPolicy RemoteSigned -File """ & root & "\launcher.ps1"""
If WScript.Arguments.Count > 0 Then
    argument = WScript.Arguments(0)
    If InStr(argument, """") Or InStr(argument, "%") Then WScript.Quit 1
    command = command & " -Database """ & argument & """"
End If
shell.Run command, 0, False
