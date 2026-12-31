# frozen_string_literal: true

target :lib do
  signature "sig"

  check "lib"

  library "cgi"
  library "digest"
  library "erb"
  library "fileutils"
  library "json"
  library "net-http"
  library "open3"
  library "openssl"
  library "securerandom"
  library "tempfile"
  library "time"
  library "timeout"
  library "tmpdir"
  library "uri"

  # Configure strictness: start lenient, tighten over time
  configure_code_diagnostics(Steep::Diagnostic::Ruby.lenient)
end
