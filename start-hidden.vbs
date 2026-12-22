' TapReq - silent launcher (no console window)
' Double-click this file to run TapReq in the system tray; paths adapt to this folder
Set fso = CreateObject("Scripting.FileSystemObject")
dir = fso.GetParentFolderName(WScript.ScriptFullName)
CreateObject("Wscript.Shell").Run "powershell.exe -NoProfile -STA -WindowStyle Hidden -ExecutionPolicy Bypass -File """ & dir & "\tapreq.ps1""", 0, False
