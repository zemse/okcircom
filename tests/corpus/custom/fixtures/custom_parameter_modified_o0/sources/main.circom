pragma circom 2.2.3;
pragma custom_templates;

// A parameter changed in the body: the gate keeps the argument values of the call.
function twice(x) {
    return 2 * x;
}

template custom G(k, arr) {
    signal input a;
    signal output o;
    k = k + 1;
    o <-- a + k + arr[1][0];
}

template Main() {
    signal input a;
    signal output o;
    component g = G(twice(5), [[1, 2], [3, 4]]);
    g.a <== a;
    o <== g.o;
}

component main = Main();
