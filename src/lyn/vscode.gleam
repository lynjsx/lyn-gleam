//// The files that `lyngl new` writes to .vscode/, so that F5 stops at breakpoints in events.

pub const files = [
  #(
    ".vscode/launch.json",
    "{
  \"version\": \"0.2.0\",
  \"configurations\": [
    {
      \"name\": \"Lyn: browser only\",
      \"type\": \"chrome\",
      \"request\": \"launch\",
      \"url\": \"http://127.0.0.1:8080\",
      \"webRoot\": \"${workspaceFolder}\",
      \"preLaunchTask\": \"lyngl dev\",
      \"skipFiles\": [\"**/_lyn/**\"]
    }
  ]
}
",
  ),
  #(
    ".vscode/tasks.json",
    "{
  \"version\": \"2.0.0\",
  \"tasks\": [
    {
      \"label\": \"lyngl dev\",
      \"type\": \"shell\",
      \"command\": \"lyngl dev --reuse\",
      \"options\": { \"cwd\": \"${workspaceFolder}\" },
      \"isBackground\": true,
      \"problemMatcher\": {
        \"owner\": \"lyn\",
        \"pattern\": { \"regexp\": \"^(__lyn_none__)(\\\\d+)(.*)$\", \"file\": 1, \"line\": 2, \"message\": 3 },
        \"background\": {
          \"activeOnStart\": true,
          \"beginsPattern\": \"^__lyn_none__$\",
          \"endsPattern\": \"Lyn-Gleam (listening|already running) on\"
        }
      }
    }
  ]
}
",
  ),
  #(
    ".vscode/settings.json",
    "{
  \"debug.allowBreakpointsEverywhere\": true
}
",
  ),
]
