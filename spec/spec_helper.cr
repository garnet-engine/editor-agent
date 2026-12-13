# Handle the subprocess role before spec parses its own CLI flags,
# irrespective of the order in which the spec files are loaded.
require "./fixtures/adapter"
require "../src/garnet-editor-agent/stdio"
require "spec"
require "file_utils"
