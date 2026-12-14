#!/bin/zsh
# Runtime profile: gives the machine to the user's apps, not to macOS.
# Runs inside the runtime (as the runtime user, passwordless sudo). Idempotent and versioned:
# services are disabled persistently (launchd override database on the Data volume) and stopped
# now. Nothing on the sealed system volume is touched. All root operations are batched into a
# single sudo invocation to avoid macOS PAM/OpenDirectory per-call latency.
#
# Kept on purpose, because apps rely on them: accountsd, cloudd (CloudKit), contactsd, quicklook,
# talagent (window restoration), usernoted, coreaudiod, networking, mobileassetd (fonts),
# keychain/security, WindowServer/Dock/Finder (the session), wallpaper (LSM's backdrop),
# App Store (appstored/appstoreagent/commerce), and Aside.
VERSION=11
STAMP=/Library/LSM/trim-version
OLD_STAMP=/Library/WSM/trim-version
U=$(id -u)

# Stop XPC-on-demand trimmed daemons that Tahoe spawns during a session and that stay stopped
# once terminated. Avoids futilely killing SIP-locked KeepAlive/Mach-pinned daemons that
# launchd immediately respawns before next reboot (persistent disables take effect on boot).
stop_leaking() {
  local running_procs p
  running_procs=$(ps -axco comm= 2>/dev/null || true)

  local -a user_kill=(
    mediaanalysisd mediaanalysisd-access photoanalysisd cloudphotod triald biomesyncd
  )
  local -a sys_kill=(
    triald_system inputanalyticsd
  )

  for p in $user_kill; do
    if echo "$running_procs" | grep -qx "$p"; then
      pkill -u "$U" -x "$p" 2>/dev/null || true
    fi
  done

  local -a active_sys=()
  for p in $sys_kill; do
    if echo "$running_procs" | grep -qx "$p"; then
      active_sys+=$p
    fi
  done
  if (( ${#active_sys} )); then
    sudo -n zsh -s -- "${active_sys[*]}" << 'ROOT_STOP' 2>/dev/null || true
      for p in ${=1}; do pkill -x "$p" 2>/dev/null || true; done
ROOT_STOP
  fi
  return 0
}

# The stamp alone isn't proof: launchd writes its override database lazily, so a runtime that
# was powered off right after trimming kept the stamp but lost the disables (seen: 10 of ~140).
# Re-apply whenever a sentinel job is no longer disabled.
applied() { launchctl print-disabled gui/$U 2>/dev/null | grep -q '"com.apple.tipsd" => disabled' &&
            launchctl print-disabled gui/$U 2>/dev/null | grep -q '"com.apple.suggestd" => disabled'; }
if [[ "$1" != "--force" && "$(cat $STAMP 2>/dev/null || cat $OLD_STAMP 2>/dev/null)" == "$VERSION" ]] && applied; then
  stop_leaking
  echo "trim: up to date (v$VERSION)"
  exit 0
fi

user_jobs=(
  # Siri, Apple Intelligence, suggestions, knowledge graph
  com.apple.assistantd com.apple.assistant_service com.apple.assistant_cdmd com.apple.siri.context.service
  com.apple.siriactionsd com.apple.siriinferenced com.apple.siriknowledged com.apple.sirittsd com.apple.SiriTTSTrainingAgent
  com.apple.intelligencecontextd com.apple.intelligenceflowd com.apple.intelligenceplatformd com.apple.intelligencetasksd
  com.apple.generativeexperiencesd com.apple.knowledge-agent com.apple.knowledgeconstructiond com.apple.suggestd
  com.apple.duetexpertd com.apple.parsecd com.apple.parsec-fbf com.apple.triald com.apple.mlhostd com.apple.translationd
  com.apple.spotlightknowledged com.apple.spotlightknowledged.importer com.apple.spotlightknowledged.updater
  com.apple.ContextStoreAgent com.apple.routined com.apple.CoreRoutine.helperservice com.apple.biomesyncd
  # Spotlight UI and indexing helpers
  com.apple.Spotlight com.apple.corespotlightd com.apple.managedcorespotlightd com.apple.metadata.mdbulkimport com.apple.helpd
  # Messages, FaceTime, calls, continuity, sharing
  com.apple.imagent com.apple.imcore.imtransferagent com.apple.imdpersistence.IMDPersistenceAgent
  com.apple.telephonyutilities.callservicesd com.apple.callhistoryd com.apple.CallHistoryPluginHelper com.apple.CallHistorySyncHelper
  com.apple.callintelligenced com.apple.sharingd com.apple.rapportd com.apple.RapportUIAgent com.apple.StatusKitAgent
  com.apple.sociallayerd com.apple.liveactivitiesd
  # Find My, family, Screen Time, device management
  com.apple.findmy.findmylocateagent com.apple.findmymacmessenger com.apple.icloud.findmydeviced.findmydevice-user-agent
  com.apple.icloud.searchpartyuseragent com.apple.familycircled com.apple.familynotificationd com.apple.FamilyControlsAgent
  com.apple.familycontrols.useragent com.apple.ScreenTimeAgent com.apple.ScreenTimeSettingsAgent com.apple.UsageTrackingAgent
  com.apple.dmd com.apple.AppSSOAgent
  # Photos, media, iCloud Drive, Music/TV libraries
  com.apple.photoanalysisd com.apple.photolibraryd com.apple.mediaanalysisd com.apple.cloudphotod com.apple.CloudPhotosConfiguration
  com.apple.amp.mediasharingd com.apple.AMPLibraryAgent com.apple.itunescloudd com.apple.bird
  # Ads, updates (the App Store and Apple ID stay on: see store_user below)
  com.apple.ap.adprivacyd com.apple.ap.promotedcontentd com.apple.SoftwareUpdateNotificationManager com.apple.financed
  # Widgets, news, weather, tips, games, home, wallet, maps, location history
  com.apple.chronod com.apple.newsd com.apple.weatherd com.apple.tipsd com.apple.gamed com.apple.homed com.apple.passd
  com.apple.navd com.apple.geod com.apple.CoreLocationAgent com.apple.notificationcenterui.agent
  # Contacts sync (contactsd itself stays), diagnostics, crash reporting, hardware we don't have
  com.apple.AddressBook.SourceSync com.apple.AddressBook.abd com.apple.AddressBook.AssistantService
  com.apple.metrickitd com.apple.diagnosticextensionsd com.apple.ReportCrash com.apple.spindump_agent
  com.apple.accessibility.heard com.apple.wifi.WiFiAgent com.apple.remindd com.apple.SafariBookmarksSyncAgent
  com.apple.AirPlayUIAgent com.apple.SidecarDisplayAgent com.apple.BiomeAgent
)
system_jobs=(
  com.apple.analyticsd com.apple.audioanalyticsd com.apple.ecosystemanalyticsd com.apple.wifianalyticsd
  com.apple.geoanalyticsd com.apple.osanalytics.osanalyticshelper com.apple.systemstats.analysis com.apple.systemstats.daily
  com.apple.systemstats.microstackshot_periodic com.apple.spindump com.apple.metadata.mds.spindump
  com.apple.PerfPowerServices com.apple.PerfPowerServicesExtended com.apple.perfpowermetricd
  com.apple.triald.system com.apple.modelmanagerd com.apple.contextstored
  com.apple.softwareupdated com.apple.mobile.softwareupdated com.apple.managedappdistributiond
  com.apple.gamepolicyd com.apple.findmymacd com.apple.findmymacmessenger com.apple.findmy.findmybeaconingd
  com.apple.icloud.findmydeviced com.apple.icloud.searchpartyd com.apple.backupd com.apple.backupd-helper
  com.apple.InstallerDiagnostics.installerdiagd com.apple.InstallerDiagnostics.installerdiagwatcher
  com.apple.wifip2pd com.apple.wifivelocityd com.apple.biometrickitd com.apple.inputanalyticsd com.apple.mediaanalysisd
  com.apple.airportd com.apple.WirelessRadioManagerd com.apple.bluetoothd com.apple.AirPlayXPCHelper com.apple.sidecar-relay
)

# The App Store and Apple ID: kept on, and switched back on for
# runtimes trimmed before v8, which had them off.
store_user=(com.apple.appstoreagent com.apple.appstorecomponentsd com.apple.commerce com.apple.amsaccountsd
            com.apple.amsengagementd com.apple.identityservicesd com.apple.followupd com.apple.FollowUpUI)
for j in $store_user; do launchctl enable gui/$U/$j 2>/dev/null; done

loaded_gui=$(launchctl list 2>/dev/null | awk 'NR>1 {print $3}')
ok=0
for j in $user_jobs; do
  launchctl disable gui/$U/$j 2>/dev/null
  if echo "$loaded_gui" | grep -qx "$j"; then
    launchctl bootout gui/$U/$j 2>/dev/null
  fi
  ok=$((ok + 1))
done

# Batch ALL root operations into ONE sudo invocation (<5s total vs >3m with per-command sudo).
root_out=$(sudo -n zsh -s -- "$U" "$VERSION" "$STAMP" "${store_user[*]}" "${user_jobs[*]}" "${system_jobs[*]}" << 'ROOT_APPLY'
  U="$1"; VERSION="$2"; STAMP="$3"
  for j in ${=4}; do launchctl enable user/$U/$j 2>/dev/null; done
  launchctl enable system/com.apple.appstored 2>/dev/null

  for j in ${=5}; do
    launchctl disable user/$U/$j 2>/dev/null
  done

  loaded_sys=$(launchctl list 2>/dev/null | awk 'NR>1 && $1 != "-" {print $3}')
  sys_ok=0; refused=()
  for j in ${=6}; do
    if launchctl disable system/$j 2>/dev/null; then sys_ok=$((sys_ok + 1)); else refused+=$j; fi
    if echo "$loaded_sys" | grep -qx "$j"; then
      launchctl bootout system/$j 2>/dev/null
    fi
  done

  # Cut diagnosticd CPU burn (~10% core) by lowering unified logging from INFO to DEFAULT.
  /usr/bin/log config --mode "level:default" >/dev/null 2>&1
  # Spotlight: stop indexing every volume (mds stays for apps that query metadata).
  mdutil -a -i off >/dev/null 2>&1
  # No automatic installs, no Time Machine prompts, skip Tahoe Setup Assistant screens.
  defaults write /Library/Preferences/com.apple.SoftwareUpdate AutomaticCheckEnabled -bool false
  defaults write /Library/Preferences/com.apple.SoftwareUpdate AutomaticDownload -bool false
  defaults write /Library/Preferences/com.apple.SoftwareUpdate AutomaticallyInstallMacOSUpdates -bool false
  defaults write /Library/Preferences/com.apple.SoftwareUpdate ConfigDataInstall -bool false
  defaults write /Library/Preferences/com.apple.SoftwareUpdate CriticalUpdateInstall -bool false
  mkdir -p "/Library/Managed Preferences"
  defaults write "/Library/Managed Preferences/com.apple.SetupAssistant.managed" SkipSetupItems -array \
    Accessibility Appearance AppleID AppStore Biometric Diagnostics FileVault iCloudDiagnostics iCloudStorage \
    Intelligence Location Privacy ScreenTime Siri SoftwareUpdate TermsOfAddress TOS TrueTone UnlockWithWatch Wallpaper Welcome
  chmod 644 "/Library/Managed Preferences/com.apple.SetupAssistant.managed.plist"
  defaults write /Library/Preferences/com.apple.commerce AutoUpdate -bool false
  defaults write /Library/Preferences/com.apple.TimeMachine DoNotOfferNewDisksForBackup -bool true 2>/dev/null
  pmset -a displaysleep 0 sleep 0 disksleep 0 powernap 0 >/dev/null 2>&1
  # No startup chime when the runtime boots (OpenCore and macOS both honour StartupMute); app sound unaffected.
  nvram StartupMute=%01 2>/dev/null
  mkdir -p /Library/LSM && echo "$VERSION" > "$STAMP"
  echo "SYS_OK=$sys_ok"
  (( ${#refused} )) && echo "REFUSED=${refused[*]}"
ROOT_APPLY
)
sys_ok=$(echo "$root_out" | sed -n 's/^SYS_OK=//p' | tail -n 1)
refused_str=$(echo "$root_out" | sed -n 's/^REFUSED=//p' | tail -n 1)
ok=$((ok + ${sys_ok:-0}))

# Interface work nobody sees: no animations, no transparency (cuts Tahoe Liquid Glass blur on llvmpipe).
defaults write NSGlobalDomain NSAutomaticWindowAnimationsEnabled -bool false
defaults write NSGlobalDomain ApplePressAndHoldEnabled -bool false
defaults write NSGlobalDomain NSWindowResizeTime -float 0.001
defaults write com.apple.universalaccess reduceMotion -bool true 2>/dev/null
defaults write com.apple.universalaccess reduceTransparency -bool true 2>/dev/null
defaults write com.apple.dock autohide -bool true
defaults write com.apple.dock launchanim -bool false
defaults write com.apple.dock mineffect -string scale
defaults write com.apple.dock expose-animation-duration -float 0
defaults write com.apple.finder DisableAllAnimations -bool true
defaults write -g QLPanelAnimationDuration -float 0
defaults write -g TISRomanSwitchState -bool true

# Nothing of macOS's own desktop may show up inside an app's window on Linux (LSM crops each
# window out of the runtime's screen): no desktop widgets, no "click wallpaper to reveal
# desktop", no Stage Manager, no edge tiling, no hot corners, no Tips banners.
defaults write com.apple.WindowManager StandardHideWidgets -bool true
defaults write com.apple.WindowManager StageManagerHideWidgets -bool true
defaults write com.apple.WindowManager EnableStandardClickToShowDesktop -bool false
defaults write com.apple.WindowManager GloballyEnabled -bool false
defaults write com.apple.WindowManager EnableTilingByEdgeDrag -bool false
defaults write com.apple.WindowManager EnableTopTilingByEdgeDrag -bool false
defaults write com.apple.WindowManager EnableTilingOptionAccelerator -bool false
for c in tl tr bl br; do defaults write com.apple.dock wvous-$c-corner -int 1; defaults write com.apple.dock wvous-$c-modifier -int 0; done
defaults write com.apple.dock show-recents -bool false
defaults write com.apple.finder CreateDesktop -bool false # no desktop icons
defaults write NSGlobalDomain NSQuitAlwaysKeepsWindows -bool false
# Don't reopen at login the apps that were open at shutdown.
defaults write com.apple.loginwindow TALLogoutSavesState -bool false
defaults write com.apple.loginwindow LoginwindowLaunchesRelaunchApps -bool false
find ~/Library/Preferences/ByHost -name "com.apple.loginwindow.*.plist" -delete 2>/dev/null
pkill -x Tips 2>/dev/null
killall Dock Finder NotificationCenter WindowManager tipsd chronod 2>/dev/null
stop_leaking

# Make the override database reach the disk before anything can power the runtime off.
sync; sleep 1; sync
on=$(launchctl print-disabled gui/$U 2>/dev/null | grep -c '=> disabled')
echo "trim: v$VERSION applied ($ok jobs off, $on disabled in the session)"
[[ -n "$refused_str" ]] && echo "trim: SIP kept: $refused_str"
exit 0
