// The read-only MCP server, as a program of its own. SPDX-License-Identifier: GPL-3.0-or-later
//
// Deliberately not a mode of the app: users grant the app Full Disk Access, and
// any program that can start the app's binary and read its output would borrow
// that grant. This helper has its own code signing identity and no grants.
#import "DIXMCPServer.h"

int main(void)
{
    return DIXRunMCPServer();
}
