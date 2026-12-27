/** Module that implements change of the user of a process.
  **/
module theprocess.user_switch;

version(Posix):

private import core.sys.posix.sys.types: uid_t, gid_t;
private import core.sys.posix.unistd: getuid, geteuid, getgid, getegid;
private import std.typecons: Nullable, nullable;

private import theprocess.exception: ProcessException;
private import theprocess.utils: findUserByUid;


// druntime does not declare getgrouplist
version(Darwin) private alias grouplist_t = int;
else private alias grouplist_t = gid_t;

private extern(C) int getgrouplist(
    const char* user, grouplist_t group, grouplist_t* groups, int* ngroups) nothrow;


/** Get IDs of all the groups the user is member of.
  *
  * Params:
  *     username = login of the user
  *     gid = main group of the process, that is included in the result
  **/
private gid_t[] getUserGroups(in string username, in gid_t gid) @trusted {
    import std.string: toStringz;

    // The number of groups is not known in advance, and getgrouplist fails if
    // they do not fit. Only some systems report the required size, thus
    // try with a larger buffer until it is enough.
    for (int size = 64; size <= 1024 * 1024; size *= 2) {
        auto groups = new grouplist_t[](size);
        int count = size;
        if (getgrouplist(username.toStringz, gid, groups.ptr, &count) >= 0)
            return cast(gid_t[]) groups[0 .. count];
    }
    throw new ProcessException("Cannot get groups of user " ~ username);
}


/** User, group and supplementary groups to be applied to a process.
  **/
package(theprocess) @safe struct UserSwitch {
    private Nullable!uid_t _uid;
    private Nullable!gid_t _gid;
    private gid_t[] _groups;

    /** Apply the user and groups to the current process.
      *
      * It is called in the child process between fork and exec, thus it must
      * not allocate, take locks or throw. Everything that needs that
      * is done in `prepareUserSwitch`.
      *
      * Returns: false on failure, the reason is in errno.
      **/
    bool apply() const nothrow @nogc @trusted {
        import core.sys.posix.unistd: setgroups, setgid, setuid;

        // User must be changed last, because after that there is
        // no permission to change groups.
        if (setgroups(_groups.length, _groups.ptr) != 0)
            return false;
        if (!_gid.isNull && setgid(_gid.get) != 0)
            return false;
        if (!_uid.isNull && setuid(_uid.get) != 0)
            return false;
        return true;
    }
}


/** Prepare the change of the user of a process.
  *
  * Params:
  *     uid = user to run process as. If null, then the user is not changed.
  *     gid = group to run process with. If null, then the group is not changed.
  *     username = login of the user, used to find its groups.
  *         If null, then it is searched by uid.
  *
  * Returns:
  *     The change to be applied, or null if the current process
  *     already runs with requested user and group.
  **/
package(theprocess) Nullable!UserSwitch prepareUserSwitch(
        in Nullable!uid_t uid,
        in Nullable!gid_t gid,
        in string username) @safe {
    immutable changeUid = !uid.isNull
        && (uid.get != getuid() || uid.get != geteuid());
    immutable changeGid = !gid.isNull
        && (gid.get != getgid() || gid.get != getegid());
    if (!changeUid && !changeGid)
        return Nullable!UserSwitch.init;

    gid_t targetGid = gid.isNull ? getegid() : gid.get;

    string login = username;
    if (login is null && !uid.isNull) {
        auto user = findUserByUid(uid.get);
        if (!user.isNull)
            login = user.get.name;
    }

    // Groups of the current process are never kept: usually it is root,
    // and its groups must not leak to the process of another user.
    auto groups = login is null ? [targetGid] : getUserGroups(login, targetGid);

    version(Darwin) {
        // The system does not accept more groups than that
        import std.algorithm.comparison: min;
        enum NGROUPS_MAX = 16;
        groups = groups[0 .. min($, NGROUPS_MAX)];
    }

    return UserSwitch(uid, gid, groups).nullable;
}


/// Test that groups of the user are found
@safe unittest {
    import std.algorithm: map, sort, uniq;
    import std.array: array;
    import std.conv: to;
    import std.string: split;

    import unit_threaded.assertions;

    import theprocess.process: Process;
    import theprocess.utils: getCurrentUser;

    auto user = getCurrentUser();
    auto expected = Process("id").withArgs("-G", user.name)
        .execute.ensureOk(true).output.split.map!(to!gid_t).array;

    getUserGroups(user.name, user.gid).sort.uniq.array
        .should == expected.sort.uniq.array;
}
