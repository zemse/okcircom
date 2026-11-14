pragma circom 2.2.3;

// A row read through an index unknown at constraint generation is one value there, so indexing it in the
// function is out of bounds.
function sum3(a) {
    return a[0] + a[1] + a[2];
}

template PartialArgument() {
    signal input i;
    signal output o;
    var m[2][3] = [[1, 2, 3], [4, 5, 6]];
    o <-- sum3(m[i]);
}

component main = PartialArgument();
