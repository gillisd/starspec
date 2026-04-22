require "zeitwerk"

##
# Top-level namespace for the starspec gem.
module Starspec
  LOADER = Zeitwerk::Loader.for_gem
  LOADER.setup

  ##
  # Base error class for starspec.
  class Error < StandardError; end
end
