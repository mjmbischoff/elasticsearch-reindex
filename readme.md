# Elasticsearch reindex util
When snapshot/restore is not available or reindexing is required(mapping, index mode,etc.), this utility can be used.

![meme](reindexing-meme.png)

original: https://xkcd.com/303/

This script indexes indices in parallel, written in bash for maximum portability. Takes a list of indices so the process 
can be started and process the whole workload without requiring manual intervention. Reindexing setup so it's idempotent.
And this utility can thus be run multiple times in case of failures. Count of documents is used as verification, and
indices with matching count are skipped. Partially completed indices benefit from skipping on conflicts.

## Usage

```
SOURCE_ES="https://source-host:9200" \
DEST_ES="https://destination-host:9200" \
PATTERN=".ds-logs-*" \
INDEX_FILE="indices.txt" \
ERROR_FILE="indices.errors.txt" \
SOURCE_API_KEY="<SOURCE_API_KEY>" \
DEST_API_KEY="<DEST_API_KEY>" \
POLL_INTERVAL_SECONDS="10" \
MAX_PARALLEL="8" \
OUTPUT_ROOT="./output" \
DASHBOARD_INTERVAL_SECONDS="2" \
AUTO_CONFIRM="false" \
REINDEX_ON_COUNT_MISMATCH="true" \
./reindex.sh
```

## Logic
We assume indices are no longer being indexed into. But as the operation can be rerun multiple times, if ingestion is 
paused, we can do one final run to converge to an exact copy. 

- Using the pattern given, a list of indices to reindex is retrieved and stored in a file.
- The resulting list is shown for approval.
- up to max parallel workers are started.
- We check the count of the source indices and the target indices.
  - If the source and target indices are the same, we skip the reindexing.
  - Otherwise, we reindex the indices.
- The reindexing request:
  - uses op_type=create combined with conflicts=proceed to make the reindexing idempotent. Existing documents are not 
     overwritten but are reported as conflicts.
  - the api call is made with wait_for_completion=false and the task is polled.
- After reindexing, we check the count of the source indices and the target indices.
  - If the source and target indices are the same, the operation succeeded.
  - Otherwise, the operation failed.

## Speed up
Parallel operations hide the time waiting for data to be queried.

### Size
The size set for the reindexing is set to 10000. If your documents are large, you might have to lower this value. Otherwise,
it allows for the largest bulk request.

### Refresh

We set the refresh to -1 and call a refresh manually. Should any of this data not be read-only, reset the refresh 
interval later.

### Tiers
If your reindexing to a fresh (unused) cluster consider targeting all the nodes by specifying the tier preference.
```
index.routing.allocation.include._tier_preference
```
https://www.elastic.co/docs/reference/elasticsearch/index-settings/data-tier-allocation#data-tier-allocation-filters
perhaps splitting and running multiple instances, one per data tier.

## TODO
- [ ] Add support for source == destination cluster
  - add pre- / postfix to index name
  - datastream support
    - atomic swap of new index and old index
    - datastream as input (vs index pattern)