AVS  := ../Sources/CAVC/avs
OBJS := $(patsubst $(AVS)/%.cpp,build/avs/%.o,$(wildcard $(AVS)/*.cpp))
WARN := -Wno-deprecated-declarations -Wno-invalid-source-encoding -Wno-writable-strings -Wno-format-security
CXXFLAGS := -arch arm64 -std=c++14 -O2 $(WARN) -I$(AVS)
LDFLAGS  := -arch arm64 -framework IOKit -framework CoreFoundation -framework CoreServices

build/probe: build/probe.o $(OBJS)
	clang++ $(LDFLAGS) -o $@ $^

build/probe.o: probe.cpp
	@mkdir -p build
	clang++ $(CXXFLAGS) -c $< -o $@

build/avs/%.o: $(AVS)/%.cpp
	@mkdir -p build/avs
	clang++ $(CXXFLAGS) -c $< -o $@

clean:
	rm -rf build
