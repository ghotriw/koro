# eSpeak-NG source for ESpeakNG.xcframework

This archive builds the `ESpeakNG.xcframework.zip` published next to it. `source/` is eSpeak-NG from
https://github.com/espeak-ng/espeak-ng at commit `@COMMIT@` (`@DESCRIPTION@`), unchanged. Its license is
the GNU General Public License v3.0 or later: see `source/COPYING` and the other `source/COPYING.*` files.

To build it, install Xcode and CMake, then run:

```sh
./build.sh
```

The build needs no network. It writes `ESpeakNG.xcframework` and `ESpeakNG.xcframework.zip` here and prints
the checksum of the zip. The published zip was built with @XCODE@. The same Xcode gives the same bytes;
another one can give others.
