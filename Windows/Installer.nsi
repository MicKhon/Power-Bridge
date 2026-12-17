Unicode true
!include "MUI2.nsh"
!include "x64.nsh"

Name "Power Bridge"
OutFile "${OUTPUT}"
InstallDir "$PROGRAMFILES64\Mac Bridge"
RequestExecutionLevel admin
SetCompressor /SOLID lzma

!insertmacro MUI_PAGE_WELCOME
!insertmacro MUI_PAGE_INSTFILES
!insertmacro MUI_PAGE_FINISH
!insertmacro MUI_UNPAGE_CONFIRM
!insertmacro MUI_UNPAGE_INSTFILES
!insertmacro MUI_LANGUAGE "Russian"

Function .onInit
    StrCpy $INSTDIR "$PROGRAMFILES64\Mac Bridge"
    ${IfNot} ${RunningX64}
        MessageBox MB_ICONSTOP "Для Power Bridge требуется Windows 11 x64."
        Abort
    ${EndIf}
FunctionEnd

Function un.onInit
    StrCpy $INSTDIR "$PROGRAMFILES64\Mac Bridge"
FunctionEnd

Section "Power Bridge"
    System::Call 'kernel32::OpenMutexW(i 0x100000, i 0, w "Local\MacBridge.Windows") p .r0'
    ${If} $0 != 0
        System::Call 'kernel32::CloseHandle(p r0)'
        MessageBox MB_ICONSTOP "Закройте Power Bridge на панели задач перед установкой."
        Abort
    ${EndIf}

    SetOutPath "$INSTDIR\app"
    File /r "${PUBLISH}\*.*"
    WriteUninstaller "$INSTDIR\Удалить Power Bridge.exe"
    Delete "$INSTDIR\Удалить Mac Bridge.exe"
    SetShellVarContext all
    CreateShortcut "$SMPROGRAMS\Power Bridge.lnk" "$INSTDIR\app\MacBridge.exe"
    Delete "$SMPROGRAMS\Mac Bridge.lnk"
    SetRegView 64
    WriteRegStr HKLM "Software\Microsoft\Windows\CurrentVersion\Uninstall\MacBridge" "DisplayName" "Power Bridge"
    WriteRegStr HKLM "Software\Microsoft\Windows\CurrentVersion\Uninstall\MacBridge" "DisplayVersion" "${VERSION}"
    WriteRegStr HKLM "Software\Microsoft\Windows\CurrentVersion\Uninstall\MacBridge" "DisplayIcon" "$INSTDIR\app\MacBridge.exe"
    WriteRegStr HKLM "Software\Microsoft\Windows\CurrentVersion\Uninstall\MacBridge" "UninstallString" '"$INSTDIR\Удалить Power Bridge.exe"'
    WriteRegDWORD HKLM "Software\Microsoft\Windows\CurrentVersion\Uninstall\MacBridge" "NoModify" 1
    WriteRegDWORD HKLM "Software\Microsoft\Windows\CurrentVersion\Uninstall\MacBridge" "NoRepair" 1
SectionEnd

Section "Uninstall"
    System::Call 'kernel32::OpenMutexW(i 0x100000, i 0, w "Local\MacBridge.Windows") p .r0'
    ${If} $0 != 0
        System::Call 'kernel32::CloseHandle(p r0)'
        MessageBox MB_ICONSTOP "Закройте Power Bridge на панели задач перед удалением."
        Abort
    ${EndIf}
    SetShellVarContext all
    Delete "$SMPROGRAMS\Power Bridge.lnk"
    RMDir /r "$INSTDIR"
    SetRegView 64
    DeleteRegKey HKLM "Software\Microsoft\Windows\CurrentVersion\Uninstall\MacBridge"
SectionEnd
