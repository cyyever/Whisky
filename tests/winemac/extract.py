"""Extract production functions verbatim, keeping diagnostic source locations."""
import json
from pathlib import Path
import sys

source, work = map(Path, sys.argv[1:])


def extract(filename, start, next_function, output, comment_boundary=True):
    path = source / filename
    text = path.read_text()
    begin = text.index(start)
    end = text.index(next_function, begin)
    if comment_boundary:
        end = text.rfind('/***********************************************************************', begin, end)
    if end <= begin:
        raise ValueError(f'Cannot locate end of {start} in {path}')
    line = text[:begin].count('\n') + 1
    (work / output).write_text(f'#line {line} {json.dumps(str(path))}\n' + text[begin:end])


extract('cocoa_event.m', 'void OnMainThread(dispatch_block_t block)',
        'macdrv_create_event_queue', 'on-main-thread.inc')
extract('window.c', '#define APP_FOCUS_ACTIVE',
        'macdrv_window_maximize_requested', 'focus-handlers.inc')
extract('cocoa_event.m', '    - (void) postEventObject:',
        '    - (void) postEvent:', 'event-post.inc', comment_boundary=False)
extract('cocoa_event.m', '    - (MacDrvEvent*) getEventMatchingMask:',
        '    - (void) discardEventsPassingTest:', 'event-get.inc', comment_boundary=False)
extract('cocoa_event.m', 'macdrv_event* macdrv_create_event(',
        'macdrv_set_query_done', 'event-references.inc')
