// Dev/probe-slot tool: writes the Calc Script UDL files into a settings dir,
// exactly as the plugin's first run would — so a probe slot sees no
// first-install notice. Usage: gen_udl "<nextpad settings dir>"
#include "CalcScriptLanguage.h"
#include <cstdio>

int main(int argc, char** argv) {
    if (argc < 2) { fprintf(stderr, "usage: gen_udl <settings dir>\n"); return 2; }
    auto r = cse::CalcScriptLanguage::ensureInstalled(argv[1], [](const std::string& l) {
        fprintf(stderr, "%s\n", l.c_str());
    });
    printf("installed=%d updated=%d\n", r.installed ? 1 : 0, r.updated ? 1 : 0);
    return 0;
}
