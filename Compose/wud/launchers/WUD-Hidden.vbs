Set shell = CreateObject("WScript.Shell")
command = Chr(34) & "C:\Program Files\PowerShell\7\pwsh.exe" & Chr(34) & " -NoLogo -NoProfile -NonInteractive -File " & Chr(34) & CreateObject("Scripting.FileSystemObject").GetParentFolderName(WScript.ScriptFullName) & "\..\operations\Invoke-WUDDailyGuard.ps1" & Chr(34)
result = shell.Run("""C:\Program Files\Python313\pythonw.exe"" -I -S -B -c ""import sys,subprocess as s;sys.exit(s.call(sys.argv[1:],creationflags=s.CREATE_NO_WINDOW))"" " & command, 0, True)
WScript.Quit result
