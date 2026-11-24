# This Source Code Form is subject to the terms of the Mozilla Public
# License, v. 2.0. If a copy of the MPL was not distributed with this
# file, You can obtain one at http://mozilla.org/MPL/2.0/.

"""Generate devtools.js, the DevTools' preferences, from the desktop's.

The desktop keeps them among its own, in browser/app/profile/firefox.js,
all together: the lines from the first of them to the end of the last,
which may span several, preprocessed as preferences are.  Any other
preference among them is an error, lest one of the desktop's come with
them."""

import io

import buildconfig
from mozbuild.preprocessor import Preprocessor

PREFIX = 'pref("devtools.'


def main(output, input_path):
    with open(input_path, encoding="utf-8") as fh:
        lines = fh.readlines()
    starts = [i for i, line in enumerate(lines) if line.lstrip().startswith(PREFIX)]
    end = starts[-1]
    while not lines[end].rstrip().endswith(");"):
        end += 1
    block = lines[starts[0] : end + 1]
    others = [
        line
        for line in block
        if line.lstrip().startswith("pref(") and not line.lstrip().startswith(PREFIX)
    ]
    assert not others, f"preferences other than the DevTools' in their block: {others}"
    pp = Preprocessor()
    pp.context.update(buildconfig.defines["ALLDEFINES"])
    result = io.StringIO()
    source = io.StringIO("".join(block))
    source.name = input_path
    pp.processFile(source, result)
    output.write(result.getvalue())
