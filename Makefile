# Build into a new file and swap it in, so rebuilding is safe while the program is running.
virtualdisplay: virtualdisplay.m
	clang -fobjc-arc -Wall -framework Foundation -framework CoreGraphics -framework IOKit $< -o $@.new
	mv $@.new $@
