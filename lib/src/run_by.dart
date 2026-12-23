/// What started this process: a coding agent, a build system, a person.
///
/// Sent as the end of the user agent (`...; via claude-code`). The service
/// cannot otherwise tell a developer typing `fl sync` from an agent or a
/// pipeline running it, and so cannot tell why a workspace's strings changed
/// or who needs to hear about an update. Only this one word is sent.
library;

import 'dart:io';

/// Set to any value to send nothing about what started the process.
const String kNoRunByEnvVar = 'FL_NO_RUN_BY';

/// A name as the service takes it: lower case, letters, digits, dots and
/// dashes, 30 characters. Empty when nothing is left.
String runByName(final String raw) {
  final String name = raw
      .trim()
      .toLowerCase()
      .replaceAll(RegExp(r'[\s_/]+'), '-')
      .replaceAll(RegExp('[^a-z0-9.-]'), '');
  return name.length > 30 ? name.substring(0, 30) : name;
}

/// The coding agent whose shell this is, from the variables each one sets.
String? _agent(final Map<String, String> env) {
  bool has(final String name) => (env[name] ?? '').isNotEmpty;
  // The shared convention; Claude Code writes "claude-code_2-1-357_agent".
  final String named = runByName((env['AI_AGENT'] ?? '').split('_').first);
  if (named.isNotEmpty) return named;
  if (has('CLAUDECODE') || has('CLAUDE_CODE')) return 'claude-code';
  if (has('CURSOR_AGENT') ||
      env['CURSOR_EXTENSION_HOST_ROLE'] == 'agent-exec') {
    return 'cursor-cli';
  }
  if (has('CURSOR_TRACE_ID')) return 'cursor';
  if (has('COPILOT_CLI') || has('COPILOT_AGENT_SESSION_ID')) {
    return 'github-copilot';
  }
  if (has('GEMINI_CLI')) return 'gemini';
  if (has('CODEX_SANDBOX') || has('CODEX_CI') || has('CODEX_THREAD_ID')) {
    return 'codex';
  }
  if (has('ANTIGRAVITY_AGENT')) return 'antigravity';
  if (has('AUGMENT_AGENT')) return 'augment';
  if (env['OPENCODE'] == '1' || has('OPENCODE_CLIENT')) return 'opencode';
  if (has('REPL_ID')) return 'replit';
  return null;
}

/// The build system, from the variable each one sets on its agents.
String? _buildSystem(final Map<String, String> env) {
  bool has(final String name) => (env[name] ?? '').isNotEmpty;
  if (has('TF_BUILD')) return 'azure-pipelines';
  if (has('GITHUB_ACTIONS')) return 'github-actions';
  if (has('GITLAB_CI')) return 'gitlab-ci';
  if (has('BITBUCKET_BUILD_NUMBER')) return 'bitbucket-pipelines';
  if (has('CI_XCODE_CLOUD')) return 'xcode-cloud';
  if (has('CM_BUILD_ID')) return 'codemagic';
  if (has('BITRISE_IO')) return 'bitrise';
  if (has('CIRCLECI')) return 'circleci';
  if (has('JENKINS_URL')) return 'jenkins';
  if (has('TEAMCITY_VERSION')) return 'teamcity';
  if (has('CI')) return 'ci';
  return null;
}

/// One word for what started this process, or empty when [kNoRunByEnvVar] is
/// set. An agent is named before the build system it may run in; without
/// either it is a `terminal` somebody types in, or a `script`.
String runBy({final Map<String, String>? env, final bool? terminal}) {
  final Map<String, String> e = env ?? Platform.environment;
  if ((e[kNoRunByEnvVar] ?? '').isNotEmpty) return '';
  return _agent(e) ??
      _buildSystem(e) ??
      ((terminal ?? (stdin.hasTerminal || stdout.hasTerminal))
          ? 'terminal'
          : 'script');
}
