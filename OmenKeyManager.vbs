Set shell = CreateObject("WScript.Shell")
scriptDir = CreateObject("Scripting.FileSystemObject").GetParentFolderName(WScript.ScriptFullName)
shell.Run "powershell.exe -ExecutionPolicy Bypass -WindowStyle Hidden -STA -File """ & scriptDir & "\OmenKeyManager.ps1""", 0, False