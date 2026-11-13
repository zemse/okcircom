pragma circom 2.2.3;

// A tag of a bus field read through an array access of the bus: tags belong to whole arrays.
bus Flag() {
    signal {binary} v;
}

template TagAfterArray() {
    signal input x;
    Flag f[2];
    f[0].v <== x;
    f[1].v <== x;
    var b = f[1].v.binary;
}

component main = TagAfterArray();
