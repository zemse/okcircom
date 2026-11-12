pragma circom 2.2.3;

include "inner.circom";
include "outer.circom";

// Component arrays with indexes 2 and 10 and three nesting levels.
template ComponentsNested(n) {
    signal input xs[n];
    signal output total;
    signal output last;
    component outers[n];
    var acc = 0;
    for (var i = 0; i < n; i++) {
        outers[i] = Outer(i % 3 + 1);
        outers[i].in <== xs[i];
        acc += outers[i].out;
    }
    total <== acc;
    component tail = Inner(7);
    tail.in <== outers[n - 1].out;
    last <== tail.out;
}

component main = ComponentsNested(12);
