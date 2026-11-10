#!/bin/bash
###
# Gather hostnames and do any necessary scrubbing of the data.
###

# Fail fast: abort on any command failure, on any unset variable, and
# on a failure in any part of a pipeline.  This ensures that a failed
# fetch or processing step cannot fall through to the completion
# signal at the end of this script.
set -euo pipefail

HOME_DIR=/home/cisa
OUTPUT_DIR=$HOME_DIR/shared/artifacts

# Create the output directory, if necessary
if [ ! -d $OUTPUT_DIR ]; then
  mkdir $OUTPUT_DIR
fi

###
# Grab any extra Federal hostnames that CYHY knows about
###
./fed_hostnames.py --output-file=$OUTPUT_DIR/cyhy_fed_hostnames.csv

###
# We need a copy of current-federal since we want to add and remove
# some things from it and use the result to define our parent domains
# when we run domain-scan.  We need the raw file, and
# domain-scan/gather modifies the fields in the CSV, so we'll use wget
# here.
###
wget https://raw.githubusercontent.com/cisagov/dotgov-data/main/current-federal.csv \
  --output-document $OUTPUT_DIR/current-federal.csv
###
# Grab our online list of extra, non-.gov domains that the
# corresponding stakeholder has requested we scan.  We have verified
# that the stakeholder controls these domains.
###
wget https://raw.githubusercontent.com/cisagov/scan-target-data/develop/current-federal-non-dotgov.csv \
  --output-document $OUTPUT_DIR/current-federal-non-dotgov.csv
###
# Concatenate current-federal.csv with the list of extra, non-.gov
# domains.
#
# Note that we drop the first (header) line of the non-.gov file
# before the concatenation.
###
tail --lines=+2 $OUTPUT_DIR/current-federal-non-dotgov.csv > /tmp/current-federal-non-dotgov.csv
cat $OUTPUT_DIR/current-federal.csv \
  /tmp/current-federal-non-dotgov.csv > $OUTPUT_DIR/current-federal_modified.csv
###
# Remove the FED.US domain.  This is really a top-level domain,
# analogous to .gov or .com.  It is only present in current-federal as
# an accident of the way the registrar treats it.
###
sed --in-place '/^fed\.us,.*/d' $OUTPUT_DIR/current-federal_modified.csv
###
# Remove all domains that belong to US Courts, since they are part of
# the judicial branch and have asked us to stop scanning them.
#
# Also remove all other domains that belong to the judicial branch.
#
# Also remove all domains that belong to the legislative branch, with
# the exception of the House of Representatives (HOR).  HOR
# specifically asked to receive HTTPS and Trustworthy Email reports,
# as discussed in CYHY-617 and OPS-2263.
#
# Instead of matching organization names, which are respelled or
# renamed upstream from time to time, we key on the "Domain type"
# field (the second column), which records the branch of government.
# A domain is associated with HOR if and only if its "Organization
# name" field (the third column) is "United States House of
# Representatives" in current-federal.
###
awk -F , \
  '!($2 == "Federal - Judicial" || ($2 == "Federal - Legislative" && $3 != "United States House of Representatives"))' \
  $OUTPUT_DIR/current-federal_modified.csv > /tmp/current-federal_filtered.csv
mv /tmp/current-federal_filtered.csv $OUTPUT_DIR/current-federal_modified.csv

###
# Gather hostnames using cisagov/dotgov-data, analytics.usa.gov, Censys, EOT,
# Rapid7's Reverse DNS v2, CyHy, and any local additions.
#
# We need --include-parents here to get the second-level domains.
#
# Censys is no longer free as of 12/1/2017, so we do not have access.
# We are instead pulling an archived version of the data from cisagov/dotgov-data
# on GitHub.
#
# Note that we have to include .gov as well as .edu, .com, and other
# top-level domains in the --suffix argument because of the domains
# included in include/current-federal-non-dotgov.csv.  The full list
# of these top-level domains is automatically extracted into the
# TOP_LEVEL_DOMAINS variable.
###
TOP_LEVEL_DOMAINS=$(cut --delimiter=, --fields=1 $OUTPUT_DIR/current-federal_modified.csv \
  | awk -F "." '{if (NR > 1) print "."$NF;}' \
  | sort --ignore-case --unique \
  | tr "[:upper:]" "[:lower:]" \
  | paste --serial --delimiters=,)
$HOME_DIR/domain-scan/gather current_federal,analytics_usa_gov,censys_snapshot,rapid,eot_2012,eot_2016,cyhy,other \
  --suffix="$TOP_LEVEL_DOMAINS" --ignore-www --include-parents \
  --parents=$OUTPUT_DIR/current-federal_modified.csv \
  --current_federal=$OUTPUT_DIR/current-federal_modified.csv \
  --analytics_usa_gov=https://analytics.usa.gov/data/live/sites.csv \
  --censys_snapshot=https://raw.githubusercontent.com/cisagov/dotgov-data/main/dotgov-websites/censys-federal-snapshot.csv \
  --rapid=https://raw.githubusercontent.com/cisagov/dotgov-data/main/dotgov-websites/rdns-federal-snapshot.csv \
  --eot_2012=https://raw.githubusercontent.com/cisagov/scan-target-data/develop/eot-2012.csv \
  --eot_2016=https://raw.githubusercontent.com/cisagov/scan-target-data/develop/eot-2016.csv \
  --cyhy=$OUTPUT_DIR/cyhy_fed_hostnames.csv \
  --other=https://raw.githubusercontent.com/cisagov/dotgov-data/main/dotgov-websites/other-websites.csv
cp results/gathered.csv gathered.csv
cp results/gathered.csv $OUTPUT_DIR/gathered.csv

# Remove extra columns in a way that is aware of the CSV format
python3 -c "
import csv

first_column = []

with open('scanme.csv', 'w') as scanme:
    writer = csv.writer(scanme)
    with open('gathered.csv', mode='r', newline='') as gathered:
        reader = csv.reader(gathered)
        header = next(reader)
        writer.writerow(header[:1])
        for row in reader:
            # Makes sure row is not empty
            if row:
                writer.writerow(row[:1])
"

# Remove characters that might break parsing
sed --in-place '/^ *$/d;/@/d;s/ //g;s/\"//g;s/'\''//g' scanme.csv

# The latest Censys snapshot contains a host name that contains a few
# carriage return characters in the middle of it.  Let's get rid of
# those.
sed --in-place 's/\r//g' scanme.csv

# We collect a few host names that contain consecutive dots.  These
# seem to always be typos, so replace multiple dots in host names with
# a single dot.
sed --in-place 's/\.\+/\./g' scanme.csv

# Move the scanme to the output directory
mv scanme.csv $OUTPUT_DIR/scanme.csv

# Let redis know we're done
redis-cli -h redis set gathering_complete true
