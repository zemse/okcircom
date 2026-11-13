pragma circom 2.2.3;

// `log` output: strings, several arguments, negative and large values, known constants, logs in
// functions, in run-time loops and in subcomponents run when their last input arrives.
function trace(n) {
    var s = 0;
    for (var i = 0; i < n; i++) {
        s += i;
        log("trace", i, s);
    }
    return s;
}

template Child(id) {
    signal input a;
    signal output b;
    log("child", id, "got", a);
    b <== a * 2;
}

template Main() {
    signal input x;
    signal input n;
    signal output y;
    signal output z;
    log("start");
    log(x, n);
    log("negative", -x, x - n, 0 - 1);
    log("constant", 42, -5, 21888242871839275222246405745257275088548364400416034343698204186575808495616);
    log("");
    log("mixed", x * 3, "and", n + 1, "end");
    component c[2];
    c[1] = Child(1);
    c[0] = Child(0);
    c[1].a <== x;
    c[0].a <== c[1].b;
    y <== c[0].b;
    z <-- trace(n);
    if (x > n) {
        log("x is larger");
    } else {
        log("n is larger or equal");
    }
    log("done", y, z);
}

component main = Main();
