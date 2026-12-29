# cxx-headers.sh: sourced before a clang++ call. Some versions of the Command Line Tools don't find their own libc++ headers
# (<string> and the rest), so name them there; Xcode finds its own.
if [[ "$(xcode-select -p)" == *CommandLineTools* ]]; then
    export CPLUS_INCLUDE_PATH=/Library/Developer/CommandLineTools/SDKs/MacOSX.sdk/usr/include/c++/v1
fi
