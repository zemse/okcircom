pragma circom 2.2.3;

// Loop-created constraints: a while loop instantiating a component array whose parameters come from
// the loop variable, nested for loops with compound steps and a parameter-sized accumulation.
function weight(i) {
    return i * i + 1;
}

template Child(k) {
    signal input in;
    signal output out;
    out <== in * k;
}

template LoopConstraints(n) {
    signal input x[n];
    signal output y[n];
    signal output s;
    component c[n];
    var acc = 0;
    var i = 0;
    while (i < n) {
        c[i] = Child(weight(i));
        c[i].in <== x[i];
        i++;
    }
    for (var j = 0; j < n; j++) {
        y[j] <== c[j].out * x[(j + 1) % n];
        acc += y[j];
        for (var k = j; k < n; k += 2) {
            acc += k * x[k];
        }
    }
    s <== acc;
}

component main = LoopConstraints(4);
