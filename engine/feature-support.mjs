import agentPackage from '@deepseek-ai/dsh-agent/package.json' with { type: 'json' };

// Stable values let hosts decide whether to present a local option or explain a dependency.
export function featureSupport(timelineEnabled, mcpOnDemandAvailable = false, mobileProgramRuntime = false,
  retainedPrograms = false, scopedPrograms = false) {
  return {
    dshVersion: agentPackage.version,
    features: {
      computerUse: { state: 'unavailable', reason: 'desktopHelperRequiresMacOSOrWindows' },
      systemProcesses: { state: 'unavailable', reason: 'requiresDesktopProcessHost' },
      desktopWebPairing: { state: 'requiresService', reason: 'requiresUpstreamWebHost' },
      desktopPRReview: { state: 'requiresService', reason: 'requiresUpstreamForgeHost' },
      cliConnectors: { state: 'unavailable', reason: 'requiresDesktopProcessHost' },
      accountHistory: { state: 'requiresService', reason: 'requiresDeepSeekAccountHost' },
      cloudVoice: { state: 'requiresService', reason: 'requiresDeepSeekVoiceService' },
      dynamicPluginSources: { state: 'unavailable', reason: 'requiresDesktopPluginLoader' },
      desktopIM: { state: 'requiresService', reason: 'requiresUpstreamIMHost' },
      timeline: timelineEnabled ? { state: 'available' } : { state: 'requiresConfiguration', reason: 'enableTimelineInWorkspace' },
      sdkPreset: { state: 'unavailable', reason: 'usesFixedMobileComposition' },
      mobileSessionPresets: { state: 'available' },
      nativeToolCalling: { state: 'available' },
      programToolCalling: mobileProgramRuntime ? { state: 'available' } : { state: 'unavailable', reason: 'usesNativeToolRegistry' },
      programToolRuntime: mobileProgramRuntime ? { state: 'available' } : { state: 'unavailable', reason: 'requiresIsolatedProgramRuntime' },
      programToolRetainedState: retainedPrograms ? { state: 'available' } : { state: 'unavailable', reason: 'requiresRetainedProgramBridge' },
      programToolScopedRepl: scopedPrograms ? { state: 'available' } : { state: 'unavailable', reason: 'requiresScopedProgramBridge' },
      sessionRecovery: { state: 'available' },
      sessionReading: { state: 'available' },
      sideConversations: { state: 'available' },
      historyArchive: { state: 'available' },
      mcp: { state: 'available' },
      mcpOnDemand: mcpOnDemandAvailable ? { state: 'available' } : { state: 'unavailable', reason: 'requiresStagedAcpAdapter' },
      mcpConfigurationImport: { state: 'available' },
    },
  };
}
