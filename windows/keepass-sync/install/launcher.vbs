Option Explicit
Dim shell, files, root, pwsh, command, argument
Set shell = CreateObject("WScript.Shell")
Set files = CreateObject("Scripting.FileSystemObject")
root = files.GetParentFolderName(files.GetParentFolderName(WScript.ScriptFullName))
pwsh = files.GetParentFolderName(root) & "\PowerShell\7\pwsh.exe"
If Not files.FileExists(pwsh) Then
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
