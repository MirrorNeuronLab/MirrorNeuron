#!/bin/sh
# Stands in for the sandbox launcher where a test covers a runner's own
# behavior. Sandbox enforcement has its own tests, which use the real launcher.
shift 3
exec "$@"
