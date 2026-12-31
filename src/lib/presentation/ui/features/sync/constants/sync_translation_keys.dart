import 'package:whph/core/application/features/sync/constants/sync_translation_keys.dart' as application;

class SyncTranslationKeys extends application.SyncTranslationKeys {
  // Messages
  static const String testingConnection = 'sync.messages.testing_connection';
  static const String syncCompleted = 'sync.messages.sync_completed';
  static const String deviceAlreadyPaired = 'sync.messages.device_already_paired';
  static const String deviceAddedSuccess = 'sync.messages.device_added_success';

  // Errors
  static const String scanError = 'sync.error.scan';
  static const String parseError = 'sync.errors.parse_message';
  static const String ipAddressError = 'sync.errors.ip_address';
  static const String connectionFailedError = 'sync.errors.connection_failed';
  static const String saveDeviceError = 'sync.errors.save_device';
  static const String syncError = 'sync.errors.sync_failed';
  static const String syncTimeoutError = 'sync.errors.sync_timeout';
  static const String syncDeviceNotFoundError = 'sync.errors.device_not_found';
  static const String versionMismatchError = 'sync.errors.version_mismatch';
  static const String deviceMismatchError = 'sync.errors.device_mismatch';
  static const String localIpError = 'sync.errors.local_ip_error';
  static const String deviceAlreadyPairedError = 'sync.errors.device_already_paired';
  static const String noServerConfiguredError = 'sync.errors.no_server_configured';

  // QR Code Dialog
  static const String qrDialogTitle = 'sync.qr_code.dialog_title';
  static const String qrDialogCloseButton = 'sync.qr_code.close_button';
  static const String qrCodeTitle = 'sync.qr_code.title';
  static const String qrCodeDescription = 'sync.qr_code.description';

  // Connect Info Dialog
  static const String connectInfoDialogTitle = 'sync.connect_info.dialog_title';
  static const String connectInfoMenuTitle = 'sync.connect_info.menu_title';
  static const String connectInfoQrTitle = 'sync.connect_info.qr_title';
  static const String connectInfoQrDescription = 'sync.connect_info.qr_description';

  // QR Scanner
  static const String scannerTitle = 'sync.scanner.title';
  static const String scannerInstruction = 'sync.scanner.instruction';

  // Mobile Server Mode
  static const String serverModeStarting = 'sync.server.starting';
  static const String serverModeActive = 'sync.server.active';
  static const String serverModeStopped = 'sync.server.stopped';
  static const String serverModeStartFailed = 'sync.server.start_failed';
  static const String serverModeStartMenu = 'sync.server.start_menu';
  static const String serverModeStopMenu = 'sync.server.stop_menu';
  static const String serverModeError = 'sync.server.error';

  // Sync Devices Page
  static const String pageTitle = 'sync.devices.title';
  static const String syncTooltip = 'sync.devices.sync_tooltip';
  static const String noDevicesFound = 'sync.devices.no_devices_found';
  static const String loadDevicesError = 'sync.devices.errors.loading';
  static const String removeDeviceError = 'sync.devices.errors.removing';
  static const String unnamedDevice = 'sync.devices.unnamed_device';
  static const String fromLabel = 'sync.devices.from_label';
  static const String toLabel = 'sync.devices.to_label';
  static const String syncInProgress = 'sync.messages.sync_in_progress';
  static const String lastSyncLabel = 'sync.devices.last_sync_label';
  static const String helpTitle = 'sync.devices.help.title';
  static const String helpContent = 'sync.devices.help.content';

  // Manual IP Entry Dialog
  static const String manualConnection = 'sync.manual.connection';
  static const String ipAddress = 'sync.manual.ip_address';
  static const String port = 'sync.manual.port';
  static const String deviceName = 'sync.manual.device_name';
  static const String optional = 'sync.manual.optional';
  static const String connectingToDevice = 'sync.manual.connecting';
  static const String cancel = 'sync.manual.cancel';
  static const String connect = 'sync.manual.connect';
  static const String ipAddressRequired = 'sync.manual.ip_required';
  static const String invalidIPFormat = 'sync.manual.invalid_ip';
  static const String portRequired = 'sync.manual.port_required';
  static const String invalidPort = 'sync.manual.invalid_port';
  static const String connectionFailed = 'sync.manual.connection_failed';
  static const String connectionError = 'sync.manual.connection_error';

  // Add Device Menu
  static const String addDevice = 'sync.add.device';
  static const String addDeviceTooltip = 'sync.add.device_tooltip';
  static const String addSyncDevice = 'sync.add.sync_device';
  static const String addSyncDeviceTitle = 'sync.add.sync_device_title';
  static const String addSyncDeviceDescription = 'sync.add.sync_device_description';
  static const String scanningForDevices = 'sync.add.scanning_for_devices';
  static const String noNearbyDevices = 'sync.add.no_nearby_devices';
  static const String noNearbyDevicesHint = 'sync.add.no_nearby_devices_hint';
  static const String alternativeMethodsHint = 'sync.add.alternative_methods_hint';
  static const String scanQRCode = 'sync.add.scan_qr_code';
  static const String refreshScan = 'sync.add.refresh_scan';
  static const String lastSeen = 'sync.add.last_seen';
  static const String alreadyAdded = 'sync.add.already_added';

  // Desktop Sync Mode
  static const String desktopSyncMode = 'sync.desktop.mode_title';
  static const String desktopClientModeStarted = 'sync.desktop.client_mode_started';
  static const String desktopClientModeStopped = 'sync.desktop.client_mode_stopped';
  static const String desktopSyncModeToggleError = 'sync.desktop.sync_mode_toggle_error';

  // Error Messages
  static const String noActiveInterfacesError = 'sync.errors.no_active_interfaces';
  static const String deviceDiscoveryFailedError = 'sync.errors.device_discovery_failed';

  // Manual Connection Dialog
  static const String pairingCodeTab = 'sync.manual.pairing_code_tab';
  static const String pairingCodeRequired = 'sync.manual.pairing_code_required';
  static const String invalidPairingCode = 'sync.manual.invalid_pairing_code';
  static const String pairingCodeLabel = 'sync.manual.pairing_code_label';
  static const String pairingCodeHint = 'sync.manual.pairing_code_hint';
  static const String pairingCodeInstruction = 'sync.manual.pairing_code_instruction';
  static const String manualEntryQrHint = 'sync.manual.manual_entry_qr_hint';
  static const String manualEntryTab = 'sync.manual.manual_entry_tab';
  static const String testConnection = 'sync.manual.test_connection';
  static const String enterServerDetails = 'sync.manual.enter_server_details';

  // Sync Connect Info Dialog

  // Additional connection test messages
  static const String connectionTimeout = 'sync.manual.connection_timeout';
  static const String connectionTestSuccessful = 'sync.manual.connection_test_successful';
  static const String connectionTestTimeout = 'sync.manual.connection_test_timeout';
  static const String connectionTestFailedNoResponse = 'sync.manual.connection_test_failed_no_response';
  static const String connectionTestFailedGeneric = 'sync.manual.connection_test_failed_generic';

  // Multi-interface connection text
  static const String multiInterfaceConnection = 'sync.multi_interface_connection';

  // Manual connection string instruction

  // Missing keys
  static const String serverModeTitle = 'sync.server.mode_title';
  static const String serverModeInactive = 'sync.server.mode_inactive';
  static const String serverModePerDevice = 'sync.server.per_device';
  static const String serverModeLimits = 'sync.server.limits';
  static const String serverModeNotificationsOff = 'sync.server.notifications_off';
  static const String serverModeBatterySettings = 'sync.server.battery_settings';
  static const String neverSynced = 'sync.devices.never_synced';
  static const String removeDevice = 'sync.devices.remove_device';

  // Per-device last sync result indicator
  static const String lastSyncSucceeded = 'sync.devices.last_sync_succeeded';
  static const String lastSyncFailed = 'sync.devices.last_sync_failed';
  static const String deviceSyncing = 'sync.devices.syncing';
  static const String deviceSyncingPercent = 'sync.devices.syncing_percent';

  // Pairing, status and removal UI (T24)
  static const String syncStatusNotReachable = 'sync.status.not_reachable';
  static const String syncStatusNotReachableHint = 'sync.status.not_reachable_hint';
  static const String syncStatusNeedsRepairing = 'sync.status.needs_repairing';
  static const String syncStatusNeedsUpdate = 'sync.status.needs_update';
  static const String syncStatusThisDeviceNeedsUpdate = 'sync.status.this_device_needs_update';
  static const String syncStatusItemsFailed = 'sync.status.items_failed';
  static const String syncStatusItemsRejected = 'sync.status.items_rejected';
  static const String syncStatusPeerPreparing = 'sync.status.preparing';
  static const String syncStatusDuplicatedIdentity = 'sync.status.duplicated_identity';
  static const String syncStatusStorageError = 'sync.status.storage_error';
  static const String syncStatusItemsCannotBeApplied = 'sync.status.items_cannot_be_applied';
  static const String syncStatusRepairBadge = 'sync.status.repair_badge';
  static const String syncStatusRepairAction = 'sync.status.repair_action';
  static const String pairingShowQr = 'sync.pairing.show_qr';
  static const String pairingInProgress = 'sync.pairing.in_progress';
  static const String pairingSuccess = 'sync.pairing.success';
  static const String pairingQrTitle = 'sync.pairing.qr.title';
  static const String pairingQrDescription = 'sync.pairing.qr.description';
  static const String pairingQrExpiresIn = 'sync.pairing.qr.expires_in';
  static const String pairingQrExpired = 'sync.pairing.qr.expired';
  static const String pairingQrUsed = 'sync.pairing.qr.used';
  static const String pairingQrRegenerate = 'sync.pairing.qr.regenerate';
  static const String pairingQrPaired = 'sync.pairing.qr.paired';
  static const String pairingQrCopyCode = 'sync.pairing.qr.copy_code';
  static const String pairingQrCodeCopied = 'sync.pairing.qr.code_copied';
  static const String pairingCodeTitle = 'sync.pairing.code.title';
  static const String pairingCodeDescription = 'sync.pairing.code.description';
  static const String pairingCodeMatch = 'sync.pairing.code.match';
  static const String pairingCodeMismatch = 'sync.pairing.code.mismatch';
  static const String pairingGroupSwitchTitle = 'sync.pairing.group_switch.title';
  static const String pairingGroupSwitchDescription = 'sync.pairing.group_switch.description';
  static const String pairingGroupSwitchConfirm = 'sync.pairing.group_switch.confirm';
  static const String pairingErrorCodeExpiredOrUsed = 'sync.pairing.errors.code_expired_or_used';
  static const String pairingErrorCodesDiffer = 'sync.pairing.errors.codes_differ';
  static const String pairingErrorCancelled = 'sync.pairing.errors.cancelled';
  static const String pairingErrorUnreachable = 'sync.pairing.errors.unreachable';
  static const String pairingErrorInvalidInvitation = 'sync.pairing.errors.invalid_invitation';
  static const String pairingErrorGroupSwitchDeclined = 'sync.pairing.errors.group_switch_declined';
  static const String pairingErrorPreparing = 'sync.pairing.errors.preparing';
  static const String pairingErrorRefused = 'sync.pairing.errors.refused';
  static const String pairingErrorNotActive = 'sync.pairing.errors.not_active';
  static const String pairingErrorRemovedDevice = 'sync.pairing.errors.removed_device';
  static const String pairingRemovedDeviceTitle = 'sync.pairing.removed_device.title';
  static const String pairingRemovedDeviceDescription = 'sync.pairing.removed_device.description';
  static const String pairingRemovedDeviceConfirm = 'sync.pairing.removed_device.confirm';
  static const String pairingRemovedDeviceRenewed = 'sync.pairing.removed_device.renewed';
  static const String removeMemberTitle = 'sync.members.remove_confirm.title';
  static const String removeMemberDescription = 'sync.members.remove_confirm.description';
  static const String removeMemberAction = 'sync.members.remove_confirm.action';
  static const String removedFromGroupTitle = 'sync.members.removed_from_group.title';
  static const String removedFromGroupDescription = 'sync.members.removed_from_group.description';
  static const String needsRepairingTitle = 'sync.members.needs_repairing.title';
  static const String needsRepairingDescription = 'sync.members.needs_repairing.description';
  static const String repairBannerTitle = 'sync.members.repair_banner.title';
  static const String repairBannerDescription = 'sync.members.repair_banner.description';
  static const String repairBannerDismiss = 'sync.members.repair_banner.dismiss';
  static const String upgradeProgress = 'sync.members.upgrade_progress';
  static const String upgradeStalled = 'sync.members.upgrade_stalled';
  static const String demoResetBlocked = 'sync.demo.reset_blocked';

  // Relay card
  static const String relayTitle = 'sync.relay.title';
  static const String relayDescription = 'sync.relay.description';
  static const String relayAdd = 'sync.relay.add';
  static const String relayAddTitle = 'sync.relay.add_title';
  static const String relayInvitationLabel = 'sync.relay.invitation_label';
  static const String relayInvitationInvalid = 'sync.relay.invitation_invalid';
  static const String relayAddAction = 'sync.relay.add_action';
  static const String relayRemove = 'sync.relay.remove';
  static const String relayRemoveTitle = 'sync.relay.remove_title';
  static const String relayRemoveDescription = 'sync.relay.remove_description';
  static const String relayLastSync = 'sync.relay.last_sync';
  static const String relayRefused = 'sync.relay.refused';
  static const String relayBehind = 'sync.relay.behind';
  static const String relayNewKeysPending = 'sync.relay.new_keys_pending';
  static const String relayLoadError = 'sync.relay.load_error';
  static const String relayAddError = 'sync.relay.add_error';
  static const String relayRemoveError = 'sync.relay.remove_error';
}
