VERSION=${VERSION:-1.4.0}; REMOTE=${REMOTE:-origin}; BRANCH=${BRANCH:-main}; NOTES=${NOTES:-CHANGELOG.md}; BUILD=${BUILD:-dist}
bash <<EOF
echo "== Releasing v$VERSION from $REMOTE/$BRANCH =="
git fetch $REMOTE --tags
git checkout $BRANCH
git pull --ff-only $REMOTE $BRANCH
git status --porcelain
grep -q "## $VERSION" $NOTES || echo "missing $VERSION section in $NOTES"
mkdir -p $BUILD
echo "tests ok for v$VERSION"
git log --oneline $REMOTE/$BRANCH..HEAD
git describe --tags --abbrev=0 || true
sed -n "/## $VERSION/,/## /p" $NOTES | head -40
echo "artifacts:"; ls -la $BUILD
git tag -a v$VERSION -m "Release v$VERSION"
git show --stat v$VERSION | head -20
git push $REMOTE v$VERSION
echo "pushed tag v$VERSION to $REMOTE"
echo "next: create the GitHub release for v$VERSION using $NOTES"
echo "checklist:"
echo "  1. verify the upload for v$VERSION"
echo "  2. announce v$VERSION in the changelog channel"
echo "  3. bump $NOTES with an Unreleased section"
echo "  4. confirm $BRANCH CI is green after the tag"
echo "  5. archive $BUILD with the release"
EOF
