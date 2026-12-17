# common functions and definitions

RED=`printf '\033[31;1m'`
GREEN=`printf '\033[32;1m'`
YELLOW=`printf '\033[33;1m'`
BLUE=`printf '\033[34;1m'`
PURPLE=`printf '\033[35;1m'`
CYAN=`printf '\033[36;1m'`
WHITE=`printf '\033[37;1m'`
BLACK=`printf '\033[0m'`

#####################################################################
# Check for helper program.
#####################################################################
verlte() {
    printf '%s\n' "$1" "$2" | sort -C -V
}

verlt() {
    ! verlte "$2" "$1"
}

check_bunub() {
	BUNUB=$(Bunub -t)

	if ! verlte "4.1" $BUNUB; then
		echo "${RED}Invalid bunub version: $BUNUB!${BLACK}"
		exit 0;
	fi
}

#####################################################################
# Svn versions.
#####################################################################
parse_svn_branch() {
   parse_svn_url | sed -e 's#^'"$(parse_svn_repository_root)"'##g' | awk -F / '{print $(NF-1)}'
}

parse_svn_url() {
  svn info 2>/dev/null | grep -e '^URL*' | sed -e 's#^URL: *\(.*\)#\1#g '
}

parse_svn_repository_root() {
  svn info 2>/dev/null | grep -e '^Repository Root:*' | sed -e 's#^Repository Root: *\(.*\)#\1\/#g '
}

#####################################################################
# Pack files in the folder and upload it.
#####################################################################
pack () {
	ARCHIVE=$1$2$3
	echo $ARCHIVE
	tar cvjf $ARCHIVE.tar.bz2 $1

	if [ $PASS ]; then
	        md5sum $ARCHIVE.tar.bz2 > $ARCHIVE.md5
		find $1 -type f -print0 | xargs -0 md5sum > $ARCHIVE-List.md5
		upload $PASS Support "$ARCHIVE.md5 $ARCHIVE.tar.bz2 $ARCHIVE-List.md5"
	fi
}



#####################################################################
# Parse global build arguments.
#####################################################################
parse_globalbuild () {
	echo "Parse: $@"
	for arg in "$@"; do
		case "$arg" in
			fast)
				FAST="fast"
				;;
			upload)
				read -rsp "Upload password: " UPLOAD_PASS
				echo ""
				;;
			quick)
				QUICK=1
				FAST="fast"
				;;
			release)
				MODE="release"
				;;
			*)
				if [[ -d "$arg" ]]; then
					BIN_PATH="$arg"
				fi
				;;
		esac
	done
}

#####################################################################
# Pack files in the folder and upload it.
#####################################################################
function pack_fana () {
	if [ $PASS ]; then
		tar -cjvf $1.tar.bz2 $1
		md5sum $1.tar.bz2 > $1.md5
		find $1 -type f -print0 | xargs --null md5sum >> $1.md5

		upload $PASS Support/Fana $1.tar.bz2
		upload $PASS Support/Fana $1.md5

		rm $1.tar.bz2 $1.md5
	else
		echo " ${RED}No password was given!${BLACK}"
	fi
}

#####################################################################
# build firmware
#####################################################################
function build_firmware () {
	if ! [[ "$QUICK" = "1" ]]; then
		cd $OURPWD/../Private
		if [ -f Build ]; then
			echo "${CYAN}Building firmware.${BLACK}"
			export PREFIX=$BASE/nesis/firmware
			./Build install $FAST
			echo "${CYAN}Building firmware complete.${BLACK}"
		fi
	fi
}


#####################################################################
# create version name
#####################################################################
function version () {
   local PROJECT=$1
   local VERSION=$2
   local MODE=$3

   local BRANCH=$(parse_svn_branch)
   local PUBLIC_VER_FILE=".version/${PROJECT}Public-$BRANCH.ver"
   local PRIVATE_VER_FILE="${PROJECT}Private.ver"

   if [ -f "${PROJECT}Private-$BRANCH.ver" ]; then
      mv "${PROJECT}Private-$BRANCH.ver" $PRIVATE_VER_FILE
   fi

   if [ ! -d ".version/.svn" ] || ! svn info .version >/dev/null 2>&1; then
		rm -rf .version
		svn co -q ^/Code/Version .version
		ln -sf "$PUBLIC_VER_FILE" NesisPublic.ver
   else
	svn up -q .version
   fi

   # Load existing public version variables if file exists
   local VERSION_TAG
   local SUBVERSION
   if [ -f "$PUBLIC_VER_FILE" ]; then
      source "$PUBLIC_VER_FILE"
   else
      cat > "$PUBLIC_VER_FILE" << EOF
# Version file on SVN
# Edit following two variables
# SUBVERSION should be integer - incremented on every release.sh build

VERSION_TAG="New"
SUBVERSION=0
EOF
      svn add "$PUBLIC_VER_FILE"
      svn ci "$PUBLIC_VER_FILE" -m "Inital public version"
   fi

   # Private definitions
   local LOCAL_TAG
	local BUILD_VER
   if ! [ -f "$PRIVATE_VER_FILE" ]; then
      cat > "$PRIVATE_VER_FILE" << EOF
# Edit following two variables - appended only in normal GlobalBuild
# BUILD_VER should be integer - incremented on every build - leave empty if not used

LOCAL_TAG=""
BUILD_VER=
EOF
   fi

   # Default if not defined in file
   VERSION_TAG=${VERSION_TAG:+-$VERSION_TAG}
   SUBVERSION=${SUBVERSION:-"0"}

   if [ "$MODE" = "release" ]; then
      SUBVERSION=$((SUBVERSION + 1))

      # Update existing variables in file or append them if missing
      if grep -q '^SUBVERSION=' "$PUBLIC_VER_FILE"; then
         sed -i "s/^SUBVERSION=.*/SUBVERSION=${SUBVERSION}/" "$PUBLIC_VER_FILE"
      else
         echo "SUBVERSION=${SUBVERSION}" >> "$PUBLIC_VER_FILE"
      fi

      if grep -Eq '^BUILD_VER=[0-9]+$' "$PRIVATE_VER_FILE"; then
         sed -i 's/^BUILD_VER=[0-9]\+$/BUILD_VER=0/' "$PRIVATE_VER_FILE"
      fi

      svn ci -q "${PUBLIC_VER_FILE}" -m "Bump version automatic."
   else
      source "$PRIVATE_VER_FILE"
      LOCAL_TAG=${LOCAL_TAG:++$LOCAL_TAG}
      if [ -n "${BUILD_VER:-}" ]; then
         BUILD_VER=$((BUILD_VER + 1))
         sed -i "s/^BUILD_VER=.*/BUILD_VER=${BUILD_VER}/" "$PRIVATE_VER_FILE"
      fi
      BUILD_VER=${BUILD_VER:+.$BUILD_VER}
   fi
   VERSION_NAME="${PROJECT}-${VERSION}.${SUBVERSION}${VERSION_TAG}${BUILD_VER}${LOCAL_TAG}"
   echo "Version: $VERSION_NAME"
}

#####################################################################
# build Fana and generate airspaces, wpt,...
#####################################################################
function build_fana () {
	cd $OURPWD/../Public/Fana/
	if [ -f fana.pro ]; then
		echo "${CYAN}Building Fana.${BLACK}"
		qmake fana.pro -r
		make -j $(nproc)
	else
		echo "Fana build failed"
		exit 1
	fi

	# check data files
	if ! [[ "$FAST" = "fast" ]]; then
		./checker
	fi

	cd bin
	echo "Fana path $(pwd)"
	if [ -f Fana ]; then
		if [[ "X$FAST" = "X" ]]; then
			echo "${CYAN}Running FANA${BLACK}"
			./Fana
		fi

		echo "Try to install"
		install -v -m 644 -p *.wpt $BASE/nesis/waypoint/
#		install -v -m 644 -p *.vtr $BASE/nesis/waypoint/
		install -v -m 644 -p *.asp $BASE/nesis/airspace/

		install -v -p -d AfDetails/ $BASE/nesis/waypoint/AfDetails
		install -m 644 -p AfDetails/*.afd $BASE/nesis/waypoint/AfDetails
	else
		echo "Missing Fana executable"
		exit 1
	fi
}

#####################################################################
# UPLOAD
#####################################################################
function upload () {
	ncftpput -u upload -p $1 -m $4 aetos.kanardia.eu $2 $3
}

#####################################################################
# DOWNLOAD
#####################################################################
function download_extract_svn () {
	NAME=$2-$(parse_svn_branch)
	download_to $1 $NAME.md5 $3
	DOWNLOAD=$(cd $3 && md5sum -c --status $NAME.md5 2>/dev/null && echo "0" || echo "1")

	if [ $DOWNLOAD -ne "0" ]; then
		rm -rf $2
	fi

	download_to $1 $NAME.tar.bz2 $3

	# incomplete extract
	if ! [ -f $2/.stamp_extracted ]; then
		rm -rf $2
	fi

	if ! [ -d $2 ]; then
		echo "Extracting to $2"
		tar -xf $3/$NAME.tar.bz2
		touch $2/.stamp_extracted
	fi
}

function download_extract () {
	download_to $1 $2.md5 $3
	DOWNLOAD=$(cd $3 && md5sum -c --status $2.md5 2>/dev/null && echo 0 || echo 1)

	PREFIX="."
	TARGET="$2"
	if ! [ -z $4 ]; then
		TARGET="$4/$2"
		PREFIX="$4"
	fi

	if [ $DOWNLOAD -ne 0 ]; then
		echo "Removing OLD $TARGET"
		rm -rf $TARGET
	fi

	download_to $1 $2.tar.bz2 $3
	TAR=$(realpath "$3/$2.tar.bz2")
	echo "TAR = $TAR"

	# incomplete extract
	if ! [ -f $TARGET/.stamp_extracted ]; then
		echo "Removing not completely extracted $TARGET"
		rm -rf $TARGET
	fi

	if ! [ -d $TARGET ]; then
		echo "Extracting to $PREFIX"
		tar -xf $TAR -C $PREFIX
		touch $TARGET/.stamp_extracted
	fi
}

#####################################################################
# Simple DOWNLOAD
#####################################################################
function download_to () {
	# -c ... continue partial files
	# --no-if-modified-since ... compare size also
	echo " Downloading $2"
	DEST=$3
	if [ -z $DEST ]; then
		DEST=".";
	fi
#	wget -N --no-cache  --no-if-modified-since --show-progress --quiet -P $DEST $1/$2 || \
	wget -N --no-cache --no-if-modified-since --no-check-certificate  --show-progress --quiet -P $DEST $1/$2 || \
		(echo "Download of ${RED}$1/$2${BLACK} failed."; return 1)

	return 0
}


# AIRAC cycles are published every 28 days, starting from Jan 1, 2020 (AIRAC 2001)
# The cycle numbering format is: YYCC, where YY is the last two digits of the year,
# and CC is a sequential cycle number (01-13) for the year.
# Note: 2020-01-02 was the first AIRAC date for 2020.
function airac () {
	# Reference date: 2020-01-02 (AIRAC 2001)
	ref_date="2020-01-02"

	# Today's date (UTC)
	# today=$(date -u +%Y-%m-%d)
	today=$1

	# Calculate days since reference
	days_since_ref=$(( ( $(date -ud "$today" +%s) - $(date -ud "$ref_date" +%s) ) / 86400 ))

	# Compute number of cycles since reference
	cycles_since_ref=$(( days_since_ref / 28 ))

	# Calculate the AIRAC year (YY) and cycle (CC)
# 	ref_year=2020
	cycles_per_year=13

	# Calculate total cycles since start of reference year
	total_cycles=$(( (2020 - 2000) * cycles_per_year + cycles_since_ref - 1))

	# Calculate the current AIRAC year and cycle number
	airac_year=$(( 2000 + (total_cycles) / cycles_per_year ))
	airac_cycle=$(( ( (total_cycles) % cycles_per_year ) + 1 ))

	# Format cycle number as two digits
	airac_cycle=$(printf "%02d" $airac_cycle)
	airac_year_short=$(printf "%02d" $(( airac_year % 100 )))

	# Compute start and end dates of the current AIRAC cycle
	cycle_start=$(date -u -d "$ref_date + $((cycles_since_ref * 28)) days" '+%Y-%m-%d')
	cycle_end=$(date -u -d "$cycle_start + 27 days" '+%Y-%m-%d')

	echo "Current AIRAC cycle: ${airac_year_short}${airac_cycle}"
	echo "Effective from: $cycle_start"
	echo "Effective until: $cycle_end"
}
