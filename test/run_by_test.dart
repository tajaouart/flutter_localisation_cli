import 'package:flutter_localisation_cli/src/run_by.dart';
import 'package:test/test.dart';

void main() {
  String by(final Map<String, String> env, {final bool terminal = false}) =>
      runBy(env: env, terminal: terminal);

  test('a coding agent is named from the variable it sets', () {
    for (final (Map<String, String> env, String name)
        in <(Map<String, String>, String)>[
      (
        <String, String>{'AI_AGENT': 'claude-code_2-1-357_agent'},
        'claude-code'
      ),
      (<String, String>{'AI_AGENT': 'github-copilot'}, 'github-copilot'),
      (<String, String>{'CLAUDECODE': '1'}, 'claude-code'),
      (<String, String>{'CURSOR_AGENT': '1'}, 'cursor-cli'),
      (
        <String, String>{'CURSOR_EXTENSION_HOST_ROLE': 'agent-exec'},
        'cursor-cli'
      ),
      (<String, String>{'CURSOR_TRACE_ID': 'abc'}, 'cursor'),
      (<String, String>{'COPILOT_AGENT_SESSION_ID': 'x'}, 'github-copilot'),
      (<String, String>{'COPILOT_CLI': '1'}, 'github-copilot'),
      (<String, String>{'GEMINI_CLI': '1'}, 'gemini'),
      (<String, String>{'CODEX_THREAD_ID': 'x'}, 'codex'),
      (<String, String>{'ANTIGRAVITY_AGENT': '1'}, 'antigravity'),
      (<String, String>{'AUGMENT_AGENT': '1'}, 'augment'),
      (<String, String>{'OPENCODE': '1'}, 'opencode'),
      (<String, String>{'REPL_ID': 'x'}, 'replit'),
    ]) {
      expect(by(env, terminal: true), name, reason: '$env');
    }
  });

  test('a build system is named, and any other one is "ci"', () {
    for (final (String variable, String name) in <(String, String)>[
      ('TF_BUILD', 'azure-pipelines'),
      ('GITHUB_ACTIONS', 'github-actions'),
      ('GITLAB_CI', 'gitlab-ci'),
      ('BITBUCKET_BUILD_NUMBER', 'bitbucket-pipelines'),
      ('CI_XCODE_CLOUD', 'xcode-cloud'),
      ('CM_BUILD_ID', 'codemagic'),
      ('BITRISE_IO', 'bitrise'),
      ('CIRCLECI', 'circleci'),
      ('JENKINS_URL', 'jenkins'),
      ('TEAMCITY_VERSION', 'teamcity'),
    ]) {
      // Most of them set CI as well.
      expect(by(<String, String>{'CI': 'true', variable: '1'}), name);
    }
    expect(by(<String, String>{'CI': 'true'}), 'ci');
  });

  test('an agent inside a build is the agent', () {
    expect(by(<String, String>{'GITHUB_ACTIONS': 'true', 'CLAUDECODE': '1'}),
        'claude-code');
  });

  test('without either it is a terminal or a script', () {
    expect(by(<String, String>{}, terminal: true), 'terminal');
    expect(by(<String, String>{}), 'script');
    // Variables set to nothing say nothing.
    expect(by(<String, String>{'CI': '', 'CLAUDECODE': ''}), 'script');
  });

  test('FL_NO_RUN_BY sends nothing', () {
    expect(by(<String, String>{'FL_NO_RUN_BY': '1', 'CLAUDECODE': '1'}), '');
  });

  test('a name is cut down to what the service takes', () {
    expect(runByName(' Claude Code '), 'claude-code');
    expect(runByName('Visual Studio Code/1.2'), 'visual-studio-code-1.2');
    expect(runByName('<script>alert(1)</script>'), 'scriptalert1-script');
    expect(runByName('x' * 50), 'x' * 30);
    expect(runByName(''), '');
  });
}
