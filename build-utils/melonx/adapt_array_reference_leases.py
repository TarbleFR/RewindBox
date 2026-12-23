"""Hogwarts Legacy: a command buffer holds one lease per texture array instead of one reference per distinct view.

IPA 857 (private journals, Hogwarts Legacy, pid 5760, Core 1621cc90; counts only). Under the incremental array policy
(EncodingPolicy.IncrementalArrayDescriptors, this title only), every command buffer that binds a texture array references
each distinct image view of it once (TextureArray.AddReferences, adapt_array_reference_deltas): 20 778 such passes and
1 785 448 references per 5 s in the heavy areas (about 18 800 a frame at 19 FPS, 7.3 command buffers a frame), each one a
command-buffer bit set on the view, its image and its allocation, an interlocked increment and a dependant entry, and the
same work undone when the command buffer completes (CommandBufferPool.FreeConsumed -> WaitAndDecrementRef). In the slow hot
profile at 21.4 FPS the render thread runs 170 of 300 samples: 42 under CommandBufferPool.Rent (29 in FreeConsumed, 18 in
WaitAndDecrementRef's releases) and 23 in TextureArray.AddReferences, about a third of its running time, on objects spread
over the heap of a device that decompresses 5 000 to 37 000 pages a second.

What a reference per view protects, and what keeps it now (render thread, as every caller of these paths):
- lifetime: a view a submitted set names must outlive the command buffers that use it. A counted view is kept alive by its
  own TextureView until that is disposed. The command buffers that hold the array's lease (bound one of its sets) take the
  view, as the walk of every element did for them, when it leaves the array (its count reaches zero) and when its
  TextureView is disposed while it is counted (before its last reference may go: TextureView.Dispose calls
  TextureStorage.NoteViewDisposed first), and every holder takes every member when the array is disposed;
- a view disposed while counted (or counted already disposed) is referenced by every later command buffer that binds the
  array, as all views were before, until it is destroyed (its elements then take the dummy, as before) or it leaves;
- inline texture uploads: TextureView.SetData records an upload in the current command buffer when its storage is in use
  there (TextureStorage.HasCommandBufferDependency), otherwise in the preload command buffer that runs before it. The storage
  now also answers true when an array that counts one of its views, or one of a storage sharing its allocation, has its lease
  held by that command buffer (a superset of the bits the per-view references set: an upload goes inline whenever it did).
Not changed: buffer texture arrays, sampler references (few, still per command buffer), the dummies, descriptor values,
slots and writes, barriers, the delivered path for arrays that are not incremental, every other title.

EncodingPolicy.ArrayReferenceLeases, fixed per array when it is created; graphics key "arrayReferenceLeases" (true by
default, Hogwarts Legacy only) gives the previous behaviour on the same binary when false. The texture array detail line
adds "lease takes N" (views taken by the holders); "reference passes" counts the lease, the disposed members and the
samplers of each pass instead of every distinct view.

Expected on the device (not measured): "reference passes ... references" about 1-3 a pass instead of about 86, the render
thread's busy time and its share under CommandBufferPool.Rent and TextureArray.AddReferences in the hot profiles lower for
the same draws. Refuted if a texture shows the wrong contents or the dummy where the previous binary did not, or if the
render thread's busy time per frame does not fall. Rollback: "arrayReferenceLeases": false, or drop the adapter from
prepare_embedded.py and the plan. Fail closed on drift.
"""
import hashlib

from adapt_session import once

ARRAY = 'src/Ryujinx.Graphics.Vulkan/TextureArray.cs'
STORAGE = 'src/Ryujinx.Graphics.Vulkan/TextureStorage.cs'
VIEW = 'src/Ryujinx.Graphics.Vulkan/TextureView.cs'
PIPELINE = 'src/Ryujinx.Graphics.Vulkan/PipelineBase.cs'
LIBRARY = 'src/Ryujinx.Library/Library.cs'
# The final preparation of Claude ca309d29 (with adapt_host_frame_constraint): the files as the earlier adapters leave them.
BASELINE = {
    ARRAY: '43a8c2057bbca1e88fa704824ed45b9e522955e5246c564ea4e3ac9953a4c51f',
    STORAGE: '608abbc5f7779f1ab072f6e8f20aace3f46f53a00beb4d73b9af95f284a2d9fa',
    VIEW: '58282a28b7b03d32fa936f32fe1f57525e5de70c853efa54d0cecdc6e9196baf',
    PIPELINE: 'a8ef05a37dfea41d53ad9a42c2f0302ae4f83722fd254e39e9b79a6081bcf298',
    LIBRARY: '9b6a9a744b727fdb59ed965162cefb8c3cfb89e5f91bd27e0194c60385707492',
}

FIELDS_OLD = '''        private List<Auto<DisposableImageView>> _newViewReferences;
        private List<Auto<DisposableSampler>> _newSamplerReferences;
'''
FIELDS_NEW = '''        private List<Auto<DisposableImageView>> _newViewReferences;
        private List<Auto<DisposableSampler>> _newSamplerReferences;

        // RewindBox (adapt_array_reference_leases): a command buffer that binds this array holds its lease (one dependant)
        // instead of a reference to each distinct view; a counted view is kept alive by its TextureView, and the holders take
        // it when it leaves or when that TextureView is disposed (TakeByHolders). The members (counted views, with their
        // TextureView) are known by their storages for the inline upload decision. A view disposed while counted is
        // referenced by every later command buffer that binds the array, as every view was. Fixed when the array is created.
        private readonly bool _leases;
        private Auto<ArrayLease> _lease;
        private CommandBufferScoped[] _leaseScopes;
        private ulong _leaseScopeMask;
        private Dictionary<Auto<DisposableImageView>, TextureView> _viewMembers;
        private List<Auto<DisposableImageView>> _disposedMembers;
        private List<(Auto<DisposableImageView> View, TextureView Owner)> _entering;
        private List<Auto<DisposableImageView>> _leaving;

        private sealed class ArrayLease : IDisposable
        {
            public void Dispose()
            {
            }
        }
'''

CONSTRUCT_OLD = '''            _incremental = EncodingPolicy.IncrementalArrayDescriptors && !isBuffer;
'''
CONSTRUCT_NEW = '''            _incremental = EncodingPolicy.IncrementalArrayDescriptors && !isBuffer;
            _leases = _incremental && EncodingPolicy.ArrayReferenceLeases; // RewindBox (adapt_array_reference_leases)
'''

SWAP_VIEW_OLD = '''                    if (counted)
                    {
                        SwapReference(_viewReferences, previous?.GetImageView(), view.GetImageView(), ref _newViewReferences);
                    }

                    _views[index + i] = view;'''
SWAP_VIEW_NEW = '''                    if (counted && _leases)
                    {
                        SwapMember(previous, view); // RewindBox (adapt_array_reference_leases)
                    }
                    else if (counted)
                    {
                        SwapReference(_viewReferences, previous?.GetImageView(), view.GetImageView(), ref _newViewReferences);
                    }

                    _views[index + i] = view;'''

SWAP_NULL_OLD = '''                    if (counted)
                    {
                        SwapReference(_viewReferences, previous?.GetImageView(), null, ref _newViewReferences);
                    }

                    _views[index + i] = null;'''
SWAP_NULL_NEW = '''                    if (counted && _leases)
                    {
                        SwapMember(previous, null); // RewindBox (adapt_array_reference_leases)
                    }
                    else if (counted)
                    {
                        SwapReference(_viewReferences, previous?.GetImageView(), null, ref _newViewReferences);
                    }

                    _views[index + i] = null;'''

REBUILD_COUNT_OLD = '''                if (elementView != null)
                {
                    if (elementView.GetUnsafe().Value.Handle != 0)
                    {
                        CollectionsMarshal.GetValueRefOrAddDefault(_viewReferences, elementView, out _) += run;
                    }'''
REBUILD_COUNT_NEW = '''                if (elementView != null)
                {
                    if (elementView.GetUnsafe().Value.Handle != 0)
                    {
                        CollectionsMarshal.GetValueRefOrAddDefault(_viewReferences, elementView, out bool seen) += run;

                        // RewindBox (adapt_array_reference_leases): a view counted now that was not a member enters below.
                        if (_leases && !seen && (_viewMembers == null || !_viewMembers.ContainsKey(elementView)))
                        {
                            (_entering ??= []).Add((elementView, _views[i]));
                        }
                    }'''

REBUILD_END_OLD = '''                if (destroyed)
                {
                    RecordChange(i, run);
                }

                i += run;
            }

            _referencesInvalid = false;
        }
'''
REBUILD_END_NEW = '''                if (destroyed)
                {
                    RecordChange(i, run);
                }

                i += run;
            }

            _referencesInvalid = false;

            if (_leases)
            {
                SyncMembers(); // RewindBox (adapt_array_reference_leases)
            }
        }

        // RewindBox (adapt_array_reference_leases): after a count of every element, the members that are no longer counted
        // leave (their holders take them) and the views counted for the first time enter.
        private void SyncMembers()
        {
            if (_viewMembers != null && _viewMembers.Count != 0)
            {
                List<Auto<DisposableImageView>> leaving = _leaving ??= [];

                foreach (Auto<DisposableImageView> member in _viewMembers.Keys)
                {
                    if (!_viewReferences.ContainsKey(member))
                    {
                        leaving.Add(member);
                    }
                }

                foreach (Auto<DisposableImageView> member in leaving)
                {
                    LeaveMember(member);
                }

                leaving.Clear();
            }

            if (_entering != null)
            {
                foreach ((Auto<DisposableImageView> member, TextureView owner) in _entering)
                {
                    EnterMember(member, owner);
                }

                _entering.Clear();
            }
        }

        // RewindBox (adapt_array_reference_leases): one element moved from `previous` to `current` (either may be null), as
        // SwapReference counts it; a view whose count reaches zero leaves, a view counted for the first time enters.
        private void SwapMember(TextureView previous, TextureView current)
        {
            Auto<DisposableImageView> previousView = previous?.GetImageView();
            Auto<DisposableImageView> currentView = current?.GetImageView();

            if (ReferenceEquals(previousView, currentView))
            {
                return;
            }

            if (previousView != null)
            {
                ref int count = ref CollectionsMarshal.GetValueRefOrNullRef(_viewReferences, previousView);

                if (!Unsafe.IsNullRef(ref count) && --count <= 0)
                {
                    _viewReferences.Remove(previousView);
                    LeaveMember(previousView);
                }
            }

            if (currentView != null && ++CollectionsMarshal.GetValueRefOrAddDefault(_viewReferences, currentView, out _) == 1)
            {
                EnterMember(currentView, current);
            }
        }

        private void EnterMember(Auto<DisposableImageView> view, TextureView owner)
        {
            if (!(_viewMembers ??= new Dictionary<Auto<DisposableImageView>, TextureView>()).TryAdd(view, owner))
            {
                return;
            }

            owner?.Storage?.NoteArrayMember(this, 1);

            // Disposed already (its last reference may be a command buffer's): referenced by every command buffer that binds
            // the array from now on, the holders first.
            if (owner == null || !owner.Valid)
            {
                TakeByHolders(view);
                (_disposedMembers ??= []).Add(view);
            }
        }

        private void LeaveMember(Auto<DisposableImageView> view)
        {
            if (_viewMembers == null || !_viewMembers.Remove(view, out TextureView owner))
            {
                return;
            }

            owner?.Storage?.NoteArrayMember(this, -1);
            _disposedMembers?.Remove(view);

            // The command buffers that bound a set of this array may name it: they keep it until they complete.
            TakeByHolders(view);
        }

        // RewindBox (adapt_array_reference_leases): each command buffer that holds the lease references the view, as the walk
        // of every element did for it. A destroyed view is not referenced (Auto.Get).
        private void TakeByHolders(Auto<DisposableImageView> view)
        {
            Auto<ArrayLease> lease = _lease;

            for (ulong mask = lease != null ? _leaseScopeMask : 0; mask != 0; mask &= mask - 1)
            {
                CommandBufferScoped scope = _leaseScopes[System.Numerics.BitOperations.TrailingZeroCount(mask)];

                if (lease.HasCommandBufferDependency(scope))
                {
                    view.Get(scope);
                    RenderDetail.ArrayLeaseTakes++;
                }
            }
        }

        /// <summary>
        /// RewindBox (adapt_array_reference_leases): the command buffer holds this array's lease (it bound one of its sets).
        /// </summary>
        internal bool LeaseHeldBy(CommandBufferScoped cbs)
        {
            return _lease != null && _lease.HasCommandBufferDependency(cbs);
        }

        /// <summary>
        /// RewindBox (adapt_array_reference_leases): a TextureView counted by this array is being disposed, before its last
        /// reference may go: the holders take its view, and every later command buffer that binds the array references it.
        /// </summary>
        internal void OnMemberViewDisposed(TextureView owner)
        {
            Auto<DisposableImageView> view = owner.GetImageView();

            if (!_leases || _viewMembers == null || !_viewMembers.ContainsKey(view))
            {
                return;
            }

            TakeByHolders(view);

            if (!(_disposedMembers ??= []).Contains(view))
            {
                _disposedMembers.Add(view);
            }
        }
'''

ADD_REFS_OLD = '''            bool destroyed = false;

            foreach (Auto<DisposableImageView> view in _viewReferences.Keys)
            {
                destroyed |= view.Get(cbs).Value.Handle == 0;
            }

            foreach (Auto<DisposableSampler> sampler in _samplerReferences.Keys)
            {
                destroyed |= sampler.Get(cbs).Value.Handle == 0;
            }

            (_dummyView ??= dummyTexture.GetImageView()).Get(cbs);
            (_dummySampler ??= dummySampler.GetSampler()).Get(cbs);

            RenderDetail.ArrayReferencePasses++;
            RenderDetail.ArrayReferencesAdded += _viewReferences.Count + _samplerReferences.Count;
'''
ADD_REFS_NEW = '''            bool destroyed = false;
            int referenced = _samplerReferences.Count;

            if (_leases)
            {
                // RewindBox (adapt_array_reference_leases): the lease, and the members disposed while counted.
                (_lease ??= new Auto<ArrayLease>(new ArrayLease())).Get(cbs);
                (_leaseScopes ??= new CommandBufferScoped[64])[cbs.CommandBufferIndex] = cbs;
                _leaseScopeMask |= 1UL << cbs.CommandBufferIndex;
                referenced++;

                if (_disposedMembers != null)
                {
                    foreach (Auto<DisposableImageView> view in _disposedMembers)
                    {
                        destroyed |= view.Get(cbs).Value.Handle == 0;
                    }

                    referenced += _disposedMembers.Count;
                }
            }
            else
            {
                foreach (Auto<DisposableImageView> view in _viewReferences.Keys)
                {
                    destroyed |= view.Get(cbs).Value.Handle == 0;
                }

                referenced += _viewReferences.Count;
            }

            foreach (Auto<DisposableSampler> sampler in _samplerReferences.Keys)
            {
                destroyed |= sampler.Get(cbs).Value.Handle == 0;
            }

            (_dummyView ??= dummyTexture.GetImageView()).Get(cbs);
            (_dummySampler ??= dummySampler.GetSampler()).Get(cbs);

            RenderDetail.ArrayReferencePasses++;
            RenderDetail.ArrayReferencesAdded += referenced;
'''

RELEASE_OLD = '''        protected override void ReleaseOwnDescriptorSets()
        {
'''
RELEASE_NEW = '''        protected override void ReleaseOwnDescriptorSets()
        {
            // RewindBox (adapt_array_reference_leases): the holders take every member, the storages forget this array, and
            // the array lets its lease go (the holders release theirs when they complete).
            if (_viewMembers != null)
            {
                foreach (KeyValuePair<Auto<DisposableImageView>, TextureView> member in _viewMembers)
                {
                    TakeByHolders(member.Key);
                    member.Value?.Storage?.NoteArrayMember(this, -1);
                }

                _viewMembers.Clear();
            }

            _disposedMembers?.Clear();
            _lease?.Dispose();
            _lease = null;

'''

STORAGE_FIELD_OLD = '''        private Dictionary<Format, TextureStorage> _aliasedStorages;
'''
STORAGE_FIELD_NEW = '''        private Dictionary<Format, TextureStorage> _aliasedStorages;

        // RewindBox (adapt_array_reference_leases): the texture arrays that count one of this storage's views (how many), and
        // the storage whose allocation this one aliases. Render thread.
        private Dictionary<TextureArray, int> _arrayMembers;
        private TextureStorage _aliasOwner;

        internal void NoteArrayMember(TextureArray array, int delta)
        {
            Dictionary<TextureArray, int> members = _arrayMembers ??= new Dictionary<TextureArray, int>(1);
            ref int count = ref System.Runtime.InteropServices.CollectionsMarshal.GetValueRefOrAddDefault(members, array, out _);
            count += delta;

            if (count <= 0)
            {
                members.Remove(array);
            }
        }

        // A view of this storage is being disposed: the arrays that count it keep it for the command buffers that hold them.
        internal void NoteViewDisposed(TextureView view)
        {
            if (_arrayMembers == null || _arrayMembers.Count == 0)
            {
                return;
            }

            foreach (TextureArray array in _arrayMembers.Keys)
            {
                array.OnMemberViewDisposed(view);
            }
        }

        private bool UsedThroughArray(CommandBufferScoped cbs)
        {
            if (_arrayMembers != null)
            {
                foreach (TextureArray array in _arrayMembers.Keys)
                {
                    if (array.LeaseHeldBy(cbs))
                    {
                        return true;
                    }
                }
            }

            return false;
        }

        // This storage, the one whose allocation it aliases and that one's aliases: the allocation is what the bits checked
        // below are shared through.
        private bool UsedThroughArrays(CommandBufferScoped cbs)
        {
            TextureStorage owner = _aliasOwner ?? this;

            if (owner.UsedThroughArray(cbs))
            {
                return true;
            }

            if (owner._aliasedStorages != null)
            {
                foreach (TextureStorage alias in owner._aliasedStorages.Values)
                {
                    if (alias.UsedThroughArray(cbs))
                    {
                        return true;
                    }
                }
            }

            return false;
        }
'''

ALIAS_OLD = '''                storage = new TextureStorage(_gd, _device, info, _allocationAuto);

                _aliasedStorages.Add(format, storage);'''
ALIAS_NEW = '''                storage = new TextureStorage(_gd, _device, info, _allocationAuto);
                storage._aliasOwner = this; // RewindBox (adapt_array_reference_leases)

                _aliasedStorages.Add(format, storage);'''

DEPENDENCY_OLD = '''            if (_foreignAllocationAuto != null)
            {
                return _foreignAllocationAuto.HasCommandBufferDependency(cbs);
            }
            else if (_allocationAuto != null)
            {
                return _allocationAuto.HasCommandBufferDependency(cbs);
            }

            return false;'''
DEPENDENCY_NEW = '''            // RewindBox (adapt_array_reference_leases): or a texture array that counts a view of it holds that command buffer's
            // lease (its views no longer get the bits from each command buffer).
            if (_foreignAllocationAuto != null)
            {
                return _foreignAllocationAuto.HasCommandBufferDependency(cbs) || UsedThroughArrays(cbs);
            }
            else if (_allocationAuto != null)
            {
                return _allocationAuto.HasCommandBufferDependency(cbs) || UsedThroughArrays(cbs);
            }

            return false;'''

VIEW_DISPOSE_OLD = '''                    _gd.Textures.Remove(this);

                    _imageView.Dispose();'''
VIEW_DISPOSE_NEW = '''                    _gd.Textures.Remove(this);

                    // RewindBox (adapt_array_reference_leases): the texture arrays that count this view keep it for the
                    // command buffers that hold them, before its last reference may go.
                    Storage?.NoteViewDisposed(this);

                    _imageView.Dispose();'''

POLICY_OLD = '''        public static bool IncrementalArrayDescriptors { get; set; }
'''
POLICY_NEW = '''        public static bool IncrementalArrayDescriptors { get; set; }

        /// <summary>
        /// RewindBox (adapt_array_reference_leases): under the incremental policy, a command buffer that binds a texture array
        /// holds one lease of it instead of a reference to each distinct view (TextureArray). Off: one reference per distinct
        /// view and command buffer, as before. Read when an array is created.
        /// </summary>
        public static bool ArrayReferenceLeases { get; set; }
'''

COUNTER_DECL_OLD = '''        public static long ArrayWriteTicks, ArrayReferencePasses, ArrayReferencesAdded, ArrayReferenceTicks;
'''
COUNTER_DECL_NEW = '''        public static long ArrayWriteTicks, ArrayReferencePasses, ArrayReferencesAdded, ArrayReferenceTicks;
        // RewindBox (adapt_array_reference_leases): views taken by the command buffers holding an array's lease.
        public static long ArrayLeaseTakes;
'''

COUNTER_TEXT_OLD = '''                .Append(ArrayCurrentBinds).Append(", sets added ").Append(ArraySlotsAdded).Append(", delivered path ")
                .Append(ArrayFallbacks);'''
COUNTER_TEXT_NEW = '''                .Append(ArrayCurrentBinds).Append(", sets added ").Append(ArraySlotsAdded).Append(", delivered path ")
                .Append(ArrayFallbacks).Append(", lease takes ").Append(ArrayLeaseTakes); // adapt_array_reference_leases'''

COUNTER_RESET_OLD = '''            ArrayCurrentBinds = ArraySlotsAdded = ArrayFallbacks = 0;
'''
COUNTER_RESET_NEW = '''            ArrayCurrentBinds = ArraySlotsAdded = ArrayFallbacks = 0;
            ArrayLeaseTakes = 0; // RewindBox (adapt_array_reference_leases)
'''

LIBRARY_OLD = '''            Ryujinx.Graphics.Vulkan.EncodingPolicy.IncrementalArrayDescriptors = hogwarts;
'''
LIBRARY_NEW = '''            Ryujinx.Graphics.Vulkan.EncodingPolicy.IncrementalArrayDescriptors = hogwarts;
            // RewindBox (adapt_array_reference_leases): one lease per texture array and command buffer instead of a reference
            // to each distinct view ("arrayReferenceLeases", on by default for this title).
            Ryujinx.Graphics.Vulkan.EncodingPolicy.ArrayReferenceLeases = EmbeddedGraphics.ArrayReferenceLeases && hogwarts;
'''

PAIRS = (
    (ARRAY, FIELDS_OLD, FIELDS_NEW),
    (ARRAY, CONSTRUCT_OLD, CONSTRUCT_NEW),
    (ARRAY, SWAP_VIEW_OLD, SWAP_VIEW_NEW),
    (ARRAY, SWAP_NULL_OLD, SWAP_NULL_NEW),
    (ARRAY, REBUILD_COUNT_OLD, REBUILD_COUNT_NEW),
    (ARRAY, REBUILD_END_OLD, REBUILD_END_NEW),
    (ARRAY, ADD_REFS_OLD, ADD_REFS_NEW),
    (ARRAY, RELEASE_OLD, RELEASE_NEW),
    (STORAGE, STORAGE_FIELD_OLD, STORAGE_FIELD_NEW),
    (STORAGE, ALIAS_OLD, ALIAS_NEW),
    (STORAGE, DEPENDENCY_OLD, DEPENDENCY_NEW),
    (VIEW, VIEW_DISPOSE_OLD, VIEW_DISPOSE_NEW),
    (PIPELINE, POLICY_OLD, POLICY_NEW),
    (PIPELINE, COUNTER_DECL_OLD, COUNTER_DECL_NEW),
    (PIPELINE, COUNTER_TEXT_OLD, COUNTER_TEXT_NEW),
    (PIPELINE, COUNTER_RESET_OLD, COUNTER_RESET_NEW),
    (LIBRARY, LIBRARY_OLD, LIBRARY_NEW),
)


def apply(source):
    paths = {name: source / name for name in BASELINE}
    for name, expected in BASELINE.items():  # empty when the adapter control reverses this adapter
        assert hashlib.sha256(paths[name].read_bytes()).hexdigest() == expected, name
    for name, old, new in PAIRS:
        once(source / name, old, new)
    return list(paths.values())
